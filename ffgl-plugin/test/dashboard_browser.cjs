// SPDX-License-Identifier: GPL-3.0-or-later
// Optional macOS Playwright test. Run after plugin_smoke.py on the same idle
// machine. Test both browsers against the actual plugin. No mock HTTP server.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const dgram = require('node:dgram');
const fs = require('node:fs');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const {setTimeout: delay} = require('node:timers/promises');
const {createInterface} = require('node:readline');
const path = require('node:path');
process.chdir(path.join(__dirname, '..'));
const url = 'http://127.0.0.1:7318/';
const fixture = '../ma3-plugin/spec/fixtures/example.trigit';

async function api(endpoint, body) {
  const response = await fetch(url + 'api/' + endpoint, {
    method: body ? 'POST' : 'GET', body,
    headers: {'X-TrigIT':'1', 'Content-Type':'text/plain'},
  });
  assert(response.ok, 'HTTP ' + response.status);
  return response.json();
}

function testSet(port) {
  const doc = JSON.parse(fs.readFileSync(fixture));
  doc.set.name = 'Festival Set';
  doc.set.destinations[0].port = port;
  const song = doc.set.songs[0];
  const titles = ['Intro', 'Midnight City', 'Wait', 'Starbright', 'Northern Lights', 'Interlude',
    'Silver Lake', 'Parallels', 'Half Light', 'Solstice', 'Daybreak', 'Neon', 'Home', 'Satellites',
    'Dusk', 'Horizon', 'Dreamers', 'Comet', 'Out of Time', 'Blue Hour', 'Overdrive', 'Finale', 'Encore', 'Walk out'];
  doc.set.songs = titles.map((name, i) => {
    const time = '01:' + String(i).padStart(2, '0');
    const address = '/composition/columns/' + (i + 1) + '/connect';
    return {
      ...song, id:String(i+1), name, start:time+':00:00', end:time+':59:24',
      startActions:[{...song.startActions[0], id:String(300+i), osc:{address, arguments:[{int:1}]}}],
    };
  });
  return doc;
}

async function test(browser, udp) {
  const log = [], errors = [];
  udp.on('message', data => log.push(data.toString().split('\0')[0]));
  const doc = testSet(udp.address().port);
  const desktop = {width:1440, height:900};
  async function createPage(options) {
    const page = await browser.newPage(options);
    page.setDefaultTimeout(5000);
    page.on('pageerror', e => errors.push(e.message));
    page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
    return page;
  }
  const page = await createPage({viewport:desktop});
  const capture = name => page.screenshot({path:'build/actual-' + name + '.png'});
  await page.goto(url);
  await page.waitForSelector('#edit[aria-pressed=true]');
  await page.waitForFunction(() => !document.getElementById('import').disabled);
  await capture('empty');
  await page.locator('#file').setInputFiles({
    name:'Test.trigit', mimeType:'application/json', buffer:Buffer.from(JSON.stringify(doc))
  });
  await page.click('#apply');
  await page.waitForSelector('#arm:enabled');
  assert.equal((await api('set')).document.set.songs.length, 24);
  await page.click('#show');
  await page.locator('.entry .pick').first().click();
  await page.click('#arm');
  await page.click('#content .danger');
  await page.waitForSelector('#disarm:visible');
  await page.click('#go');
  await delay(250);
  assert.deepEqual(log, ['/composition/columns/1/connect']);

  let frame = 0;
  const timer = setInterval(() => {
    const n = frame++;
    const data = Buffer.from([65,114,116,45,78,101,116,0,0,151,0,14,0,0,n%25,20+Math.floor(n/25),1,1,1]);
    udp.send(data, 6454, '127.0.0.1');
  }, 40);
  try {
    await page.waitForFunction(() => document.getElementById('current').textContent === 'Midnight City');
    assert.deepEqual(log, ['/composition/columns/1/connect', '/composition/columns/2/connect']);
    await page.locator('.entry .pick').nth(2).click();
    await delay(2200);
    for (const [width, height] of [[1440,900],[1024,768],[390,844],[320,640]]) {
      await page.setViewportSize({width,height});
      await delay(120);
      assert(await page.evaluate(() => innerWidth >= document.documentElement.scrollWidth), 'Overflow at ' + width);
      await capture(width);
    }
    await page.setViewportSize(desktop);
    await page.click('#devices');
    await page.click('#enableAccess');
    await page.waitForSelector('#disableAccess');
    const access = await api('access');
    assert.equal(access.host, 'FFGL');
    if (access.urls.length) {
      await page.waitForSelector('#joinQR');
      assert.equal(await page.textContent('#joinCode'), access.code);
      assert.equal(await page.textContent('#joinAddress'), access.urls[0]);
      const canvas = await page.locator('#joinQR').evaluate(node => node.toDataURL().split(',')[1]);
      fs.writeFileSync('build/actual-qr.png', Buffer.from(canvas,'base64'));
      // Compare only a digest, keeping the session key out of screenshots and logs.
      fs.writeFileSync('build/actual-qr.sha256', require('node:crypto').createHash('sha256')
        .update(access.urls[0] + '#key=' + access.key).digest('hex'));
    }
    await page.click('#close');
    try {
      const mobile = await createPage({viewport:{width:390,height:844}, hasTouch:true, isMobile:true});
      await mobile.goto('http://127.0.0.1:' + access.port + '/#key=' + access.key);
      await mobile.waitForSelector('#disarm:visible');
      assert(!mobile.url().includes(access.key));
      await mobile.tap('#disarm');
      await page.waitForSelector('#arm:visible');
      assert.equal((await api('status')).armed, false);
      await mobile.close();

      const tablet = await createPage({viewport:{width:768,height:1024}, hasTouch:true, isMobile:true});
      // Loopback can be either listener. A 401 from the first status poll opens the code form.
      const before = errors.length;
      await tablet.goto('http://127.0.0.1:' + access.port + '/');
      await tablet.waitForSelector('#pairCode');
      if (errors.length === before + 1 && errors[before].includes('401')) errors.pop();
      await tablet.fill('#pairCode',access.code);
      await tablet.tap('#pairSubmit');
      await tablet.waitForSelector('#arm:visible');
      assert.equal((await api('access')).code, '');
      await tablet.close();
    } finally {
      await api('access','off');
    }

    await page.click('#lock');
    await page.waitForSelector('#lock[aria-pressed=true]');
    await page.click('#lock');
    await page.waitForSelector('#lock[aria-pressed=false]');
    await page.click('#edit');
    await page.locator('.entry .pick').nth(1).click();
    await capture('editor');
    await page.click('#actionsTab');
    await capture('actions');
    for (const pane of ['tools','log']) {
      await page.click('button[data-pane=' + pane + ']');
      await capture(pane);
    }
    const download = page.waitForEvent('download');
    await page.click('#export');
    const saved = JSON.parse(fs.readFileSync(await (await download).path()));
    assert.deepEqual(saved.set.songs, doc.set.songs);
    assert.equal(saved.set.destinations[0].port, udp.address().port);
    assert.deepEqual(errors, []);
  } finally {
    clearInterval(timer);
  }
}

async function main() {
  const udp = dgram.createSocket('udp4');
  udp.bind(0, '127.0.0.1');
  await once(udp, 'listening');
  const host = spawn('build/ffgl-test',['build/TrigIT.bundle/Contents/MacOS/TrigIT', fixture,'--serve'],
    {stdio:['pipe','pipe','inherit']});
  const exit = once(host, 'exit');
  let browser;
  try {
    const output = createInterface({input:host.stdout});
    let ready = false;
    for await (const line of output) {
      if (line.includes('Serving empty Set')) { ready = true; break; }
    }
    assert(ready, 'Could not start the offscreen plugin');
    browser = await chromium.launch({executablePath:process.env.CHROMIUM_PATH});
    await test(browser, udp);
  } finally {
    udp.close();
    host.stdin.end('\n');
    if (browser) await browser.close();
  }
  assert.equal((await exit)[0], 0);
  console.log('Passed desktop, tablet and paired mobile dashboard checks.');
}

main().catch(e => { console.error(e); process.exitCode = 1; });
