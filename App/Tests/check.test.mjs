import test from 'node:test';
import assert from 'node:assert/strict';
import {createServer,connect} from 'node:net';
import {once} from 'node:events';
import {spawnSync} from 'node:child_process';
import {pattern,send,packet,ffmpeg} from '../Desktop/check.mjs';
const frames=pattern();
test('FFmpeg 解码测试图 30 帧',()=>{
 const r=spawnSync(ffmpeg,['-v','error','-f','h264','-i','pipe:0','-f','framemd5','-'],{input:Buffer.concat(frames)});
 assert.equal(r.status,0);
 assert.equal(r.stdout.toString().split('\n').filter(x=>x.startsWith('0,')).length,30);
});
for(const accepted of [false,true])test(accepted?'同步时间、窗口与音视频计数':'非独立接收器不发送媒体',async()=>{
 let video=0,audio=0,stamp,start;
 const srv=createServer(s=>{
   let buf=Buffer.alloc(0);
   s.on('error',()=>{});
   s.on('data',chunk=>{
     buf=Buffer.concat([buf,chunk]);
     while(buf.length>=16){
       const len=buf.readUInt32BE(8),type=buf[5],seq=buf.readUInt32BE(12);
       if(buf.length<16+len)return;
       const d=buf.subarray(16,len+16);buf=buf.subarray(len+16);
       if(type===1){
         const hello=JSON.parse(d);
         assert.equal(hello.pairCode,'654321');
         delete hello.pairCode;
         const ready=packet(2,0,Buffer.from(JSON.stringify({...hello,standalonePlayer:accepted})));
         s.write(ready.subarray(0,9));setTimeout(()=>s.write(ready.subarray(9)),5);
       }else if(type===10){
         assert.equal(seq,++video);stamp=d.readDoubleBE();start??=stamp;
         assert(Math.abs(stamp-start-(seq-1)/30)<0.00001);
         assert.equal(d.readBigUInt64BE(24),BigInt(seq));
         assert.deepEqual(d.subarray(40),frames[(seq-1)%30]);
         if(seq%3===0)s.write(packet(11,0,Buffer.from(JSON.stringify({videoConsumedSequence:seq,videoWindow:6}))));
       }else if(type===4){
         assert.equal(seq,++audio);assert.equal(d.readDoubleBE(),stamp);
         assert.equal(d.length,3208);
         assert.equal(d.subarray(8).some(x=>x!==0),(seq-1)%30<3);
         s.write(packet(5,seq,Buffer.from([4])));
       }else assert.equal(type,6);
     }
   });
 });
 srv.listen(0,'127.0.0.1');await once(srv,'listening');
 const s=connect(srv.address().port,'127.0.0.1');
 try{
   const job=send(s,'654321',frames,36);
   if(accepted)assert.deepEqual(await job,{videoAccepted:36,audioReceived:36});
   else await assert.rejects(job,/非独立/);
   assert.equal(video,accepted?36:0);assert.equal(audio,video);
 }finally{s.destroy();srv.close();}
});
