// Real app bundle: where a plan is on sale (`trial.buy`, me_trial.go) a trial
// that is over is offered the plan — the bar's button, its words and the 用量
// page's line — and 申请转正 is nowhere; with nothing on sale the bar asks an
// admin as before.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { chromium } from '../../browser-transport/node_modules/playwright/index.mjs';
const browser=await chromium.launch({headless:true,...(process.env.CHROME_BIN?{executablePath:process.env.CHROME_BIN}:{})});
const shots=process.env.TRIAL_PLAN_ARTIFACTS||'';
try {
  for(const buy of [true,false]) for(const width of [1280,390]) {
    const context=await browser.newContext({viewport:{width,height:800},locale:'zh-CN'});
    const page=await context.newPage();
    const errors=[];page.on('pageerror',e=>errors.push(e.message));
    const asks=[];
    const trial={state:'spent',tokens:3_000_000,used_tokens:3_012_000,sessions:1,sessions_now:0,days_left:3,
      until:new Date(Date.now()+3*864e5).toISOString(),...(buy?{buy:true}:{})};
    await page.route('**/*',async route=>{
      const url=new URL(route.request().url());
      if(!url.pathname.startsWith('/v1/')){
        const rel=url.pathname.replace(/^\/app\/?/,'');
        const name=rel.startsWith('assets/')||rel==='manifest.webmanifest'?rel:'index.html';
        return route.fulfill({body:await readFile(new URL(`../dist/app/${name}`,import.meta.url)),contentType:name.endsWith('.js')?'application/javascript':name.endsWith('.css')?'text/css':'text/html'});
      }
      let data={};
      if(url.pathname==='/v1/me') data={role:'user',person:'alice',name:'Alice',pages:['app']};
      if(url.pathname==='/v1/chat/home')data={unified:true};
      if(url.pathname==='/v1/fleet/tasks')data={tasks:[]};
      if(url.pathname==='/v1/fleet/sessions')data={sessions:[],board:{rows:[],count:0,groups:{}}};
      if(url.pathname==='/v1/me/usage')data={limit:{},trial,today:0,week:0,days:[]};
      if(url.pathname==='/v1/me/trial/upgrade'){asks.push(route.request().method());data={upgrade_asked:new Date().toISOString()};}
      return route.fulfill({json:data});
    });
    await page.goto('https://fleet-trial.invalid/app/me/usage');
    const bar=page.locator('[data-trial="spent"]');
    await bar.waitFor();
    if(buy){
      const plan=bar.locator('[data-trial-plan]');
      assert.equal(await plan.count(),1,'the bar offers the plan');
      assert.equal(await plan.getAttribute('href'),'/app/me/plan');
      assert.match(await bar.innerText(),/开通套餐后继续使用/);
      assert.equal(await page.getByText('申请转正').count(),0,'no 申请转正 anywhere where a plan is sold');
      assert.equal(await bar.getByRole('link',{name:'开通套餐'}).count(),1,'one way on, not two');
      await page.locator('[data-upgrade="plan"]').waitFor();
      assert.equal(await page.locator('[data-upgrade="plan"] a').getAttribute('href'),'/app/me/plan');
    } else {
      assert.equal(await bar.locator('[data-trial-plan]').count(),0);
      assert.match(await bar.innerText(),/申请转正后继续使用/);
      await bar.getByRole('button',{name:'申请转正'}).click();
      await bar.getByText('已申请转正').waitFor();
    }
    assert.deepEqual(asks,buy?[]:['POST']);
    const box=await bar.boundingBox();
    assert.ok(box&&box.width<=width+1,'the bar fits the screen');
    if(shots)await page.screenshot({path:`${shots}/trial-${buy?'plan':'ask'}-${width}.png`});
    assert.deepEqual(errors,[]);
    await context.close();
  }
  console.log('trial-plan-browser: ok');
} finally { await browser.close(); }
