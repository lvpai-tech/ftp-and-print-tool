const cdn = 'https://cdn.hilvpai.com/ftp-client/prd/';
// 本地预览使用生产清单快照。上线时需由同源 latest.json 驱动。
const releases = [
  ['Windows','x64','EXE','33.8 MiB','windows-x64/setup/lvpai-ftp-0.4.5-46-windows-x64-setup.exe'],
  ['macOS','Apple 芯片','DMG','48.1 MiB','macos-arm64/lvpai-ftp-0.4.5-49-macos-arm64.dmg'],
  ['macOS','Intel 芯片'],['Android','手机和平板'],['iOS','iPhone 和 iPad']
];
const icons = {
  Windows:'M1 4l9-1.3V11H1zm10.5-1.5L23 1v10H11.5zM1 12.5h9v8.8L1 20zm10.5 0H23V23l-11.5-1.5z',
  macOS:'M17 0c.2 3-2 5.5-5 5.7C12 3 14.1.4 17 0M21.6 8c-4.4 3-3.1 8 .5 9.3-1.3 3-3.3 6.5-5.7 6.5-1.6 0-2.4-1-4.2-1-1.9 0-2.7 1-4.1 1C5 23.8 1.6 17 1.6 12.6 1.6 8.5 4.2 6 7.6 6c1.9 0 3.3 1.1 4.6 1.1S15.3 6 17 6c1.9 0 3.6.7 4.6 2',
  Android:'M2 16a10 10 0 0 1 5-8.6L5 4l1-.5 2.1 3.4a11 11 0 0 1 8 0L18 3.5l1 .5-2 3.4a10 10 0 0 1 5 8.6zM7 12a1 1 0 1 0 2 0 1 1 0 1 0-2 0m8 0a1 1 0 1 0 2 0 1 1 0 1 0-2 0'
};
const down = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12m-5-5 5 5 5-5M4 15v5h16v-5"/></svg>';
const copy = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="8" y="8" width="13" height="13" rx="3"/><path d="M15 5q0-2-3-2H6Q3 3 3 6v6q0 3 2 3"/></svg>';
const main = document.querySelector('main');
const variants = {A:'产品展示',B:'设备选择',C:'版本列表'};
const url = new URL(location.href);
let variant = url.searchParams.get('variant');
if (!Object.hasOwn(variants,variant)) variant='A';
let selected = /Android/.test(navigator.userAgent)?3:/iPhone|iPad/.test(navigator.userAgent)?4:/Mac/.test(navigator.platform)?1:0;
function card(i) {
  const [name,chip,ext,size,file]=releases[i];
  return `<article class="${file?'ready':'pending'}">
    <svg class="platform" viewBox="0 0 24 24"><path fill="currentColor" fill-rule="evenodd" d="${icons[name]||icons.macOS}"/></svg>
    <div><strong>${name}</strong><small>${chip}</small></div>
    ${file?`<p>v0.4.5　·　${ext}　·　${size}</p>
    <div class="actions"><a href="${cdn+file}" aria-label="下载 ${name} ${chip}">${down}立即下载</a>
    <button onclick="copyLink(this,${i})" aria-label="复制 ${name} 下载链接" title="复制下载链接">${copy}</button></div>`:'<em>暂未发布</em>'}
  </article>`;
}
async function copyLink(button,i) {
  const link=cdn+releases[i][4];
  try {
    await navigator.clipboard.writeText(link);
    button.textContent='已复制';
    setTimeout(()=>button.innerHTML=copy,1800);
  } catch { window.prompt('复制安装包链接',link); }
}
const art='<img class="art" src="camera.prototype.svg" alt="橙色相机与山海风景照片">';
const intro='<div class="intro"><b>ZHENJI　/　DOWNLOAD</b><h1>下载帧集快拍</h1><p>自动收图、云端上传、现场打印。</p></div>';
const mobileHint='<p class="hint">在手机上浏览？复制安装包链接，发送到电脑安装。</p>';
function VariantA(){
  return `<section class="hero">${intro}${art}</section><h2>电脑版</h2>${mobileHint}
    <section class="grid">${card(0)+card(1)}</section>
    <h2>其他版本</h2><section class="others">${[2,3,4].map(card).join('')}</section>`;
}
function VariantB(){
  return `<section class="split"><div>${art}${intro}</div>
    <section><h2>选择设备</h2><select aria-label="选择设备" onchange="selected=+this.value;render()">
    ${releases.map(([n,c],i)=>`<option value="${i}" ${selected===i?'selected':''}>${n} · ${c}</option>`).join('')}
    </select>${card(selected)}<p>Windows 和 Apple 芯片版 macOS 可下载。手机用户可选择电脑版并复制链接。</p></section></section>`;
}
function VariantC(){
  return `<h1>全部版本</h1>${mobileHint}<section class="list">${releases.map((_,i)=>card(i)).join('')}</section>`;
}
function render(){
  main.className=variant;
  main.innerHTML=({A:VariantA,B:VariantB,C:VariantC})[variant]();
  document.querySelector('nav span').textContent='原型 '+variant+'　'+variants[variant];
}
function cycle(step){
  variant='ABC'[('ABC'.indexOf(variant)+step+3)%3];
  url.searchParams.set('variant',variant);
  if(location.protocol!=='file:') history.replaceState(null,'',url);
  render(); window.scrollTo(0,0);
}
document.addEventListener('keydown',e=>{
  if(guide.open||e.target.matches('select,input,textarea,[contenteditable]'))return;
  if(['ArrowLeft','ArrowRight'].includes(e.key))cycle(e.key==='ArrowLeft'?-1:1);
});
render();
