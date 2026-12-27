// Fixed test pattern only. The peer must identify itself as the standalone app.
import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {existsSync} from 'node:fs';
import {createInterface} from 'node:readline/promises';
import {randomUUID} from 'node:crypto';
import {setTimeout as sleep} from 'node:timers/promises';
import {listMobileCameraUsbDevices,openMobileCameraUsbSocket} from './mobile-camera-usbmux.mjs';

const bundled=fileURLToPath(new URL('../../../assets/ffmpeg/windows-x64/ffmpeg.exe',import.meta.url));
export const ffmpeg=process.env.FFMPEG || (existsSync(bundled)?bundled:'ffmpeg');
export function pattern(){
  const result=spawnSync(ffmpeg,['-v','error','-f','lavfi','-i','testsrc2=size=360x640:rate=30',
    '-vf',"drawbox=x=30:y=50:w=300:h=70:color=white:t=fill:enable='lt(n,3)'",
    '-frames:v','30','-c:v','libx264','-preset','veryfast','-tune','zerolatency',
    '-profile:v','high','-level:v','5.1','-x264-params','aud=1:repeat-headers=1:keyint=30:scenecut=0',
    '-f','h264','pipe:1'],{maxBuffer:8388608,windowsHide:true});
  if(result.status!==0) throw Error(result.error?.message||result.stderr.toString());
  const raw=result.stdout, starts=[];
  for(let i=0;i+5<raw.length;i++){
    if(raw.readUInt32BE(i)===1 && (raw[i+4]&31)===9)starts.push(i);
  }
  if(starts.length!==30||starts[0]!==0)throw Error('测试视频不含 30 个完整访问单元');
  return starts.map((v,i)=>raw.subarray(v,starts[i+1]??raw.length));
}
export function packet(type,sequence,payload=Buffer.alloc(0)){
  const head=Buffer.alloc(16);
  head.write('DSHU');head[4]=1;head[5]=type;
  head.writeUInt32BE(payload.length,8);head.writeUInt32BE(sequence,12);
  return Buffer.concat([head,payload]);
}
function pair(i,frame,origin){
  const v=Buffer.alloc(40),a=Buffer.alloc(8+3200);
  const t=origin+i/30;
  v.writeDoubleBE(t);a.writeDoubleBE(t);
  v.writeDoubleBE(i/30,8);v.writeDoubleBE(30,16);v.writeBigUInt64BE(BigInt(i+1),24);
  v.writeUInt32BE(1,32);v.writeUInt32BE(1,36);
  if(i%30<3)for(let n=0;n<1600;n++){
    const k=i%30*1600+n;
    a.writeInt16LE(Math.round(2300*Math.sin(2*Math.PI*880*k/48000)*Math.min(1,k/120,(4799-k)/120)),8+n*2);
  }
  return Buffer.concat([packet(10,i+1,Buffer.concat([v,frame])),packet(4,i+1,a)]);
}
export async function send(socket,code,frames,count=300){
  const identity={projectId:'standalone-check',sessionId:randomUUID(),sourceVersion:1,
    quality:{encoding:'h264',protocolVersion:3,timing:'source',width:360,height:640,frameRate:30,codec:'avc1.640033'},
    videoPresentation:'camera-latest-v1',capabilities:['video-window-v1','av-sync-v1']};
  let ready=false,capacity=6,consumed=0,audio=0,buf=Buffer.alloc(0),failure;
  socket.on('error',e=>{failure=e;});
  socket.on('close',()=>{failure??=Error('手机已断开');});
  socket.on('data',chunk=>{
    try{
      buf=Buffer.concat([buf,chunk]);
      while(buf.length>=16){
        const length=buf.readUInt32BE(8),type=buf[5],seq=buf.readUInt32BE(12);
        if(buf.toString('ascii',0,4)!=='DSHU'||buf[4]!==1||length>16384)throw Error('无效响应');
        if(buf.length<16+length)return;
        const body=buf.subarray(16,16+length);buf=buf.subarray(16+length);
        if(type===2){
          const r=JSON.parse(body);
          if(ready||r.sessionId!==identity.sessionId||!r.standalonePlayer||
             !identity.capabilities.every(x=>r.capabilities?.includes(x)))throw Error('非独立播放器或同步协商失败');
          ready=true;
        } else if(type===11){
          const s=JSON.parse(body);
          if(Number.isInteger(s.videoWindow)&&Number.isInteger(s.videoConsumedSequence)){
            capacity=Math.max(0,Math.min(8,s.videoWindow));consumed=s.videoConsumedSequence;
          }
        } else if(type===5&&body[0]===4)audio=seq;
        else if(type===7||type===6)throw Error('手机拒绝配对或停止接收');
      }
    }catch(e){failure=e;socket.destroy();}
  });
  socket.resume();
  async function wait(test,ms){
    const deadline=performance.now()+ms;
    while(!test()){
      if(failure)throw failure;
      if(performance.now()>deadline)throw Error('等待手机响应超时');
      await sleep(2);
    }
    if(failure)throw failure;
  }
  try{
    socket.write(packet(1,0,Buffer.from(JSON.stringify({...identity,pairCode:code}))));
    await wait(()=>ready,5000);
    const start=performance.now();
    for(let i=0;i<count;i++){
      await sleep(Math.max(0,start+1000*i/30-performance.now()));
      await wait(()=>i-consumed<capacity && i-audio<12 && !socket.writableNeedDrain,500);
      if(performance.now()-start-1000*i/30>150)throw Error('发送超出同步窗口，已停止');
      socket.write(pair(i,frames[i%30],start/1000));
    }
    await wait(()=>consumed===count&&audio===count,1200);
    await sleep(400);
    if(failure)throw failure;
    socket.end(packet(6,0));
    return {videoAccepted:consumed,audioReceived:audio};
  }catch(e){socket.destroy();throw e;}
}
async function main(){
  const devices=await listMobileCameraUsbDevices();
  if(!devices.length)throw Error('未检测到 USB 手机');
  const frames=pattern(),ui=createInterface({input:process.stdin,output:process.stdout});
  let id,code;
  try{
    devices.forEach((d,i)=>console.log(i+1,d.label));
    id=devices.length===1?devices[0].id:devices[Number(await ui.question('手机序号：'))-1]?.id;
    if(!id)throw Error('设备选择无效');
    code=(await ui.question('独立播放器六位配对码：')).trim();
    if(!/^\d{6}$/.test(code))throw Error('配对码无效');
  }finally{ui.close();}
  console.log(await send(await openMobileCameraUsbSocket({deviceId:id}),code,frames));
}
if(process.argv[1]===fileURLToPath(import.meta.url))main().catch(e=>{console.error(e.message);process.exitCode=1;});
