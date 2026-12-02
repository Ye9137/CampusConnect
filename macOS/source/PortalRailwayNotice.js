(() => {
  const notice = document.querySelector('#edit_body.divbg');
  if (!notice?.getClientRects().length || !notice.querySelector('#advertTime') ||
      !notice.querySelector('form[name="f79"] input[type="hidden"][name="DDDDD"]') ||
      !notice.querySelector('form[name="f78"] input[type="hidden"][name="upass"]') ||
      !document.querySelector('script[src*="/eportal/extern/nanjingtiedao/"][src*="/pc_79.js"]') ||
      document.querySelector('input[type="password"]')) return '';
  const text = notice.innerText.replace(/\s+/g, '');
  if (!text.includes('校园网络使用须知') || !text.includes('点击任意位置')) return '';
  if (!window.jQuery?._data?.(notice, 'events')?.click?.length) return 'waiting';
  if (window.__campusOpenedRailwayNotice !== notice) {
    window.__campusOpenedRailwayNotice = notice;
    notice.click();
  }
  return 'opening';
})()
