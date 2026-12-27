// Windows Apple Mobile Device Service, local IPC only. The wire layout follows
// libusbmuxd's documented plist protocol; no pairing records or credentials read.
// https://github.com/libimobiledevice/libusbmuxd/blob/master/src/libusbmuxd.c
import {connect as netConnect} from 'node:net';

const MAX_PLIST_BYTES = 512 * 1024, MAX_DEPTH = 16, MAX_NODES = 8192;
const DEFAULT_ENDPOINT = Object.freeze({host:'127.0.0.1',port:27015});
export const MOBILE_CAMERA_USB_PORT = 6193;
export const usbFailure = (suffix,message,statusCode=503) => Object.assign(new Error(message),{code:`MOBILE_CAMERA_USB_${suffix}`,statusCode});
const invalidPlist = () => usbFailure('HANDSHAKE_INVALID','Apple USB 服务返回了无效数据');
const abortReason = signal => signal?.reason instanceof Error ? signal.reason : usbFailure('CANCELLED','USB 连接已取消',409);

function decodeText(text) {
  return text.replace(/&([^;\s]{1,24});|&/gu,(whole,entity) => {
    const named={amp:'&',lt:'<',gt:'>',quot:'"',apos:"'"};
    if (Object.hasOwn(named,entity)) return named[entity];
    if (entity && /^#(?:[0-9]+|x[0-9a-fA-F]+)$/u.test(entity)) {
      const code=entity[1]==='x'?parseInt(entity.slice(2),16):Number(entity.slice(1));
      if (code===9||code===10||code===13||(code>=32&&code<=0xd7ff)||(code>=0xe000&&code<=0xfffd)||(code>=0x10000&&code<=0x10ffff)) return String.fromCodePoint(code);
    }
    throw invalidPlist();
  });
}

/** Small bounded XML plist parser. No DTD processing, entity expansion or IO. */
export function decodeUsbmuxPlist(bytes) {
  if (!Buffer.isBuffer(bytes)||bytes.length>MAX_PLIST_BYTES) throw invalidPlist();
  let xml;
  try {xml=new TextDecoder('utf-8',{fatal:true}).decode(bytes);} catch {throw invalidPlist();}
  if (/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/u.test(xml)) throw invalidPlist();
  xml=xml.replace(/^\uFEFF/u,'').trim();
  xml=xml.replace(/^<\?xml\s+version=["']1\.0["'](?:\s+encoding=["']UTF-8["'])?\s*\?>\s*/iu,'');
  // plistlib/libplist emit this standard declaration. Internal subsets and all
  // other declarations are rejected, never resolved as local files or URLs.
  xml=xml.replace(/^<!DOCTYPE\s+plist\s+PUBLIC\s+["']-\/\/Apple(?: Computer)?\/\/DTD PLIST 1\.0\/\/EN["']\s+["']http:\/\/www\.apple\.com\/DTDs\/PropertyList-1\.0\.dtd["']\s*>\s*/u,'');
  if (xml.includes('<!')||xml.includes('<?')) throw invalidPlist();
  let index=0,nodes=0;
  const whitespace=()=>{while(index<xml.length&&/\s/u.test(xml[index]))index++;};
  const take=expected=>{whitespace();if(!xml.startsWith(expected,index))throw invalidPlist();index+=expected.length;};
  function value(depth=0) {
    if(depth>MAX_DEPTH||++nodes>MAX_NODES)throw invalidPlist();
    whitespace();
    const match=/^<(dict|array|string|key|integer|real|true|false|data|date)(\s*\/?)>/u.exec(xml.slice(index));
    if(!match)throw invalidPlist();
    const tag=match[1],empty=match[2].includes('/');index+=match[0].length;
    if(tag==='dict') {
      const result=Object.create(null);if(empty)return result;
      while(true) {
        whitespace();if(xml.startsWith('</dict>',index)){index+=7;return result;}
        if(!/^<key(?:\s*\/?)>/u.test(xml.slice(index)))throw invalidPlist();
        const key=value(depth+1);
        if(typeof key!=='string'||Object.hasOwn(result,key))throw invalidPlist();
        result[key]=value(depth+1);
      }
    }
    if(tag==='array') {
      const result=[];if(empty)return result;
      while(true) {whitespace();if(xml.startsWith('</array>',index)){index+=8;return result;}result.push(value(depth+1));}
    }
    let text='';
    if(!empty) {
      const end=xml.indexOf(`</${tag}>`,index);if(end<0)throw invalidPlist();
      text=xml.slice(index,end);if(text.includes('<'))throw invalidPlist();index=end+tag.length+3;
    }
    if(tag==='true'||tag==='false'){if(text.trim())throw invalidPlist();return tag==='true';}
    text=decodeText(text);
    if(tag==='integer') {
      if(!/^-?\d+$/u.test(text.trim()))throw invalidPlist();
      const number=Number(text);if(!Number.isSafeInteger(number))throw invalidPlist();return number;
    }
    if(tag==='real'){if(!text.trim()||!Number.isFinite(Number(text)))throw invalidPlist();return Number(text);}
    if(tag==='data') {
      const encoded=text.replace(/\s/gu,'');
      if(!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/u.test(encoded))throw invalidPlist();
      return Buffer.from(encoded,'base64');
    }
    return text;
  }
  whitespace();
  const root=/^<plist\s+version=["']1\.0["']\s*>/u.exec(xml.slice(index));
  if(!root)throw invalidPlist();index+=root[0].length;
  const result=value();take('</plist>');whitespace();
  if(index!==xml.length||!result||Array.isArray(result)||typeof result!=='object')throw invalidPlist();
  return result;
}

function encodeRequest(values) {
  const escape=value=>String(value).replace(/[&<>"']/gu,char=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&apos;'}[char]));
  const fields={ClientVersionString:'DSH-USB-1',ProgName:'LiveMaster',kLibUSBMuxVersion:3,...values};
  const body=Buffer.from(`<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>${Object.entries(fields).map(([key,value])=>`<key>${escape(key)}</key>${typeof value==='number'?`<integer>${value}</integer>`:`<string>${escape(value)}</string>`}`).join('')}</dict></plist>`);
  const header=Buffer.alloc(16);header.writeUInt32LE(body.length+16,0);header.writeUInt32LE(1,4);header.writeUInt32LE(8,8);header.writeUInt32LE(1,12);
  return Buffer.concat([header,body]);
}

export function usbDeadline(signal,timeoutMs=2500) {
  if(!Number.isFinite(timeoutMs)||timeoutMs<=0)throw usbFailure('OPTIONS_INVALID','USB 连接超时设置无效',400);
  const controller=new AbortController();
  const abort=()=>controller.abort(abortReason(signal));
  const timer=setTimeout(()=>controller.abort(usbFailure('TIMEOUT','USB 连接超时，请检查手机接收开关')),timeoutMs);
  if(signal?.aborted)abort();else signal?.addEventListener('abort',abort,{once:true});
  return {signal:controller.signal,dispose(){clearTimeout(timer);signal?.removeEventListener('abort',abort);}};
}

function validateEndpoint(endpoint) {
  if(endpoint.host!=='127.0.0.1'||!Number.isInteger(endpoint.port)||endpoint.port<1||endpoint.port>65535)throw usbFailure('OPTIONS_INVALID','USB 服务地址必须为本机',400);
}
function openSocket({endpoint=DEFAULT_ENDPOINT,dial=netConnect},signal) {
  validateEndpoint(endpoint);
  return new Promise((resolve,reject)=>{
    if(signal.aborted){reject(abortReason(signal));return;}
    let socket;
    const cleanup=()=>{socket?.removeListener('connect',connected);socket?.removeListener('error',failed);signal.removeEventListener('abort',aborted);};
    const failed=()=>{cleanup();socket?.destroy();reject(usbFailure('DRIVER_UNAVAILABLE','Apple USB 服务不可用，请检查 Apple 设备驱动'));};
    const aborted=()=>{cleanup();socket?.destroy();reject(abortReason(signal));};
    const connected=()=>{cleanup();socket.setNoDelay(true);resolve(socket);};
    try {socket=dial(endpoint);socket.on('error',()=>{});socket.once('error',failed);socket.once('connect',connected);signal.addEventListener('abort',aborted,{once:true});}
    catch {failed();}
  });
}
function readExactly(socket,length,signal) {
  return new Promise((resolve,reject)=>{
    const cleanup=()=>{socket.removeListener('readable',read);socket.removeListener('error',failed);socket.removeListener('end',failed);socket.removeListener('close',failed);signal.removeEventListener('abort',aborted);};
    const failed=()=>{cleanup();reject(usbFailure('CONNECT_FAILED','USB 连接未能建立，请检查手机接收开关'));};
    const aborted=()=>{cleanup();reject(abortReason(signal));};
    const read=()=>{const bytes=socket.read(length);if(bytes!==null){cleanup();resolve(bytes);}else if(socket.destroyed||socket.readableEnded)failed();};
    if(signal.aborted){aborted();return;}
    socket.on('readable',read);socket.once('error',failed);socket.once('end',failed);socket.once('close',failed);signal.addEventListener('abort',aborted,{once:true});read();
  });
}
function writeRequest(socket,bytes,signal) {
  return new Promise((resolve,reject)=>{
    const aborted=()=>{signal.removeEventListener('abort',aborted);reject(abortReason(signal));};
    if(signal.aborted){aborted();return;}
    signal.addEventListener('abort',aborted,{once:true});
    socket.write(bytes,error=>{signal.removeEventListener('abort',aborted);if(error)reject(usbFailure('CONNECT_FAILED','USB 服务连接中断'));else resolve();});
  });
}
async function exchange(socket,values,signal) {
  await writeRequest(socket,encodeRequest(values),signal);
  const header=await readExactly(socket,16,signal),length=header.readUInt32LE(0);
  if(length<=16||length>MAX_PLIST_BYTES+16||header.readUInt32LE(4)!==1||header.readUInt32LE(8)!==8||header.readUInt32LE(12)!==1)throw invalidPlist();
  return decodeUsbmuxPlist(await readExactly(socket,length-16,signal));
}
async function devices(options,signal) {
  const socket=await openSocket(options,signal);
  try {
    const result=await exchange(socket,{MessageType:'ListDevices'},signal);
    if(!Array.isArray(result.DeviceList)||result.DeviceList.length>256)throw invalidPlist();
    const seen=new Set(),seenIds=new Set(),found=[];
    for(const item of result.DeviceList) {
      const props=item?.Properties;
      if(props?.ConnectionType!=='USB')continue;
      const serial=props.SerialNumber,id=item.DeviceID;
      if(typeof serial!=='string'||!serial.trim()||serial.length>200||/[\u0000-\u001f\u007f]/u.test(serial)||!Number.isInteger(id)||id<1||id>0xffffffff||seen.has(serial)||seenIds.has(id))throw invalidPlist();
      seen.add(serial);seenIds.add(id);found.push({serial,id});
    }
    return found;
  } finally {socket.destroy();}
}

/** Optional endpoint/dial are only injected by isolated tests; defaults are fixed local IPC. */
export async function listMobileCameraUsbDevices({signal,timeoutMs=2500,...options}={}) {
  const deadline=usbDeadline(signal,timeoutMs);
  try {return (await devices(options,deadline.signal)).map(({serial})=>({id:serial,label:`USB 设备（尾号 ${serial.slice(-6)}）`}));}
  finally {deadline.dispose();}
}

/** Re-enumerate USB immediately before connecting; never choose a network fallback. */
export async function openMobileCameraUsbSocket({deviceId,signal,timeoutMs=2500,...options}) {
  if(typeof deviceId!=='string'||!deviceId.trim()||deviceId.length>200||/[\u0000-\u001f\u007f]/u.test(deviceId))throw usbFailure('OPTIONS_INVALID','请选择有效的 USB 设备',400);
  const deadline=usbDeadline(signal,timeoutMs);
  let socket;
  try {
    const found=(await devices(options,deadline.signal)).find(device=>device.serial===deviceId);
    if(!found)throw usbFailure('DEVICE_NOT_FOUND','未找到指定的 USB 设备，请检查数据线',409);
    socket=await openSocket(options,deadline.signal);
    const port=((MOBILE_CAMERA_USB_PORT&0xff)<<8)|(MOBILE_CAMERA_USB_PORT>>>8);
    const result=await exchange(socket,{MessageType:'Connect',DeviceID:found.id,PortNumber:port},deadline.signal);
    if(result.MessageType!=='Result'||result.Number!==0)throw usbFailure('CONNECT_FAILED','无法连接手机 USB 接收端，请开启手机接收',409);
    socket.pause();return socket;
  } catch(error) {socket?.destroy();throw error;}
  finally {deadline.dispose();}
}
