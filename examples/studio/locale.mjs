import assert from "node:assert/strict";
import {english} from "../../pollydb-studio/locale.mjs";
import {downloadWorker} from "../../pollydb-studio/transfers.mjs";
import {page,guestPage,guestEnglish,pageEnglish} from "../../pollydb-studio/page.mjs";
import {home,homeEnglish} from "../../pollydb-studio/demo.mjs";
for(const [zh,en] of [[page,pageEnglish],[guestPage,guestEnglish],[home,homeEnglish]]){
  assert.match(zh,/<html[^>]*lang="zh-CN"/);
  assert.match(en,/<html[^>]*lang="en"/);
  for(const html of [zh,en]){
    assert.equal(html.match(/id="language"/g).length,1);
    for(const [,code] of html.matchAll(/<script>(.*?)<\/script>/gs)) new Function(code);
  }
  assert.ok(zh.includes('studio-language-change'));
  assert.ok(!zh.includes("location.reload()"));
  if(zh===home)continue;
  for(const [id,cn,label] of [["history","历史记录","History"],["diff","差异","Diff"],["graph","分支图谱","Graph"]]){
    assert.ok(zh.includes('id="'+id+'">'+cn+'</button>'));
    assert.ok(en.includes(JSON.stringify(cn)+":"+JSON.stringify(label)));
  }
  assert.ok(en.includes('["在售","缺货"]'));
}
assert.doesNotMatch(english(downloadWorker.toString()),/[一-鿿]/);
console.log("Studio locales OK");
