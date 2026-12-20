import assert from "node:assert/strict";
import {english,localeScript} from "../../pollydb-studio/locale.mjs";
import {downloadWorker} from "../../pollydb-studio/transfers.mjs";
import {page,guestPage,guestEnglish,pageEnglish} from "../../pollydb-studio/page.mjs";
import {home,homeEnglish} from "../../pollydb-studio/demo.mjs";
for(const [zh,en] of [[page,pageEnglish],[guestPage,guestEnglish],[home,homeEnglish]]){
  assert.match(zh,/<html[^>]*lang="zh-CN"/);
  assert.match(en,/<html[^>]*lang="en"/);
  for(const html of [zh,en]){
    assert.equal(html.match(/id="language"/g).length,1);
    assert.ok(/<header>[^]*?id="language"[^>]*>[^<]*<\/button>\s*<\/header>/.test(html));
    for(const [,code] of html.matchAll(/<script>(.*?)<\/script>/gs)) new Function(code);
  }
  assert.ok(zh.includes('studio-language-change'));
  // Sign-out and expired sessions reload the page. Language changes must not.
  assert.ok(!localeScript(zh===home).includes("location.reload()"));
  if(zh===home)continue;
  assert.ok(!zh.includes("adminLink"));
  assert.ok(/class="brand">.*?<\/div>\s*<button id="connection" popovertarget="accountMenu"/.test(zh));
  for(const [id,cn,label] of [["history","历史记录","History"],["diff","差异","Diff"],["graph","分支图谱","Graph"]]){
    assert.ok(zh.includes('id="'+id+'">'+cn+'</button>'));
    assert.ok(en.includes(JSON.stringify(cn)+":"+JSON.stringify(label)));
  }
  assert.ok(en.includes('["在售","缺货"]'));
}
assert.ok(page.includes('data-app="studio"')&&page.includes('<title>PollyDB Studio</title>'));
assert.ok(guestPage.includes('data-app="pollyhub"')&&guestPage.includes('<title>PollyHub</title>'));
for(const control of ['manageUsers','usersDialog','community','storage','storagePanel']){
  assert.ok(page.includes('id="'+control+'"'));
  assert.ok(!guestPage.includes('id="'+control+'"'));
}
assert.doesNotMatch(english(downloadWorker.toString()),/[一-鿿]/);
console.log("Studio locales OK");
