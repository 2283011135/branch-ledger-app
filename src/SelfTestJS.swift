// SelfTestJS.swift — 在真实 WebView 里跑的端到端自检脚本
//
// 由 callAsyncJavaScript 执行（支持 await + return），返回 [{ok, name, detail}]。
// 直接用页面里的 S / render / modalScan / gitImport / buildDoc 等真实函数，不是替身。
//
// 不写死任何具体仓库名 / 路径：要扫描的根目录由外壳注入
// （window.__LEDGER_SELFTEST_ROOT ← 环境变量 BL_ROOT），断言全部基于
// 「动态扫出来的仓库」自身性质（基线是 16 进制 + 是主分支祖先、repoId 归属完整…）。

import Foundation

enum SelfTestJS {
    static let harness = """
    const out = [];
    const ck = (ok, name, detail) => out.push({ ok: !!ok, name: name, detail: detail || '' });
    const cks = (name, detail) => out.push({ ok: true, skip: true, name: name, detail: detail || '' });
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const view = () => document.getElementById('view').innerHTML;
    const go = k => document.querySelector('[data-act="nav"][data-k="' + k + '"]').click();
    const waitFor = async (fn, ms) => {
      const t0 = Date.now();
      while (Date.now() - t0 < (ms || 30000)) { if (fn()) return true; await sleep(60); }
      return false;
    };
    const isHex = s => typeof s === 'string' && /^[0-9a-f]{7,40}$/.test(s);
    const ROOT = window.__LEDGER_SELFTEST_ROOT
      || ((typeof CFG !== 'undefined' && CFG.root) ? CFG.root : '');
    // 11f 拖动排序留下的探针：末尾塞进 meta，交给 D 段读 SQLite 核对「顺序真的落库了」。
    // 声明的这么早是为了容错 —— 万一 11f 之前的某段抛异常，末尾那行也不会因为 TDZ 再炸一次。
    let dragProbe = { bid: '', ids: '' };

    try {
      // ── 1 数据来源与桥
      ck(window.__LEDGER_MODE === 'mac', '运行在 Mac 桥模式', window.__LEDGER_MODE);
      ck(S.repos.length === 0 && S.branches.length === 0, '首屏是空台账（不自动 seed）',
         'repos=' + S.repos.length + ' branches=' + S.branches.length);
      ck(S.typeDefs.length === 10, '物料类型从 SQLite 读回', S.typeDefs.length + ' 种');
      const pong = await window.ledgerBridge.call('ping', {});
      ck(pong && pong.pong === true, 'JS → Swift 桥往返', JSON.stringify(pong));

      // ── 1b 整表替换的两条路径（「载入示例数据」「清空台账」都会整体换掉 S）
      S = seedState(); render();
      ck(S.branches.length >= 3 && S.repos.length >= 1, '载入示例数据（整表替换）',
         S.branches.length + ' 条分支 / ' + S.repos.length + ' 个仓库');
      ck(S.branches.every(b => !!STATUS[b.status]), '示例数据的状态全在三态之内',
         Array.from(new Set(S.branches.map(b => b.status))).join('/'));
      S = emptyState(); render();
      ck(S.branches.length === 0 && S.repos.length === 0, '清空台账回到空态');

      // ── 2 仓库页空态
      go('repos');
      ck(view().indexOf('还没有仓库') >= 0, '仓库页显示空态');

      // ── 3 真实扫描根目录（真跑 git for-each-ref + merge-base）
      ck(!!ROOT, '扫描根目录已注入', ROOT || '（BL_ROOT 为空，无法扫描）');
      document.getElementById('cfgRoot').value = ROOT;
      modalScan();
      const gotRows = await waitFor(() => document.querySelectorAll('.gitck').length > 0, 90000);
      ck(gotRows, '扫描根目录拿到分支行', document.querySelectorAll('.gitck').length + ' 行');
      if (!gotRows) throw new Error('扫描不到分支：BL_ROOT=' + ROOT + ' 下没有 git 仓库？');

      document.querySelectorAll('.gitck').forEach(c => c.checked = true);
      gitImport();
      ck(S.repos.length >= 1, '导入后仓库进台账',
         S.repos.length + ' 个：' + S.repos.map(r => r.name).join('、'));
      ck(S.branches.length >= 1, '导入后分支进台账', S.branches.length + ' 条');

      // ── 4 基线口径：值必须是 16 进制 commit（「是主分支祖先」由 Swift 侧独立交叉验证）
      const withBase = S.branches.filter(b => b.masterBase);
      const badHex = withBase.filter(b => !isHex(b.masterBase));
      ck(withBase.length > 0, '有分支算出 master 基线', withBase.length + ' / ' + S.branches.length + ' 条');
      ck(badHex.length === 0, '基线都是 16 进制 commit',
         badHex.length ? ('异常：' + badHex.slice(0, 3).map(b => b.name + '=' + b.masterBase).join('、'))
                       : ('来源标记 ' + Array.from(new Set(withBase.map(b => b.masterBaseHow))).join(' / ')));
      const noHow = withBase.filter(b => !b.masterBaseHow);
      ck(noHow.length === 0, '每条基线都带来源标记（能区分 merge 快照 / 共同祖先）', noHow.length + ' 条缺来源');

      // ── 5 归属完整性：每条分支都要落在某个已登记仓库里
      const repoIds = new Set(S.repos.map(r => r.id));
      const orphan = S.branches.filter(b => !repoIds.has(b.repoId));
      ck(orphan.length === 0, '分支的 repoId 都指向已登记仓库', orphan.length + ' 条孤儿');
      const owned = S.repos.reduce((n, r) => n + S.branches.filter(b => b.repoId === r.id).length, 0);
      ck(owned === S.branches.length, '每条分支都归属唯一仓库（总数对得上）',
         S.repos.map(r => r.name + ':' + S.branches.filter(b => b.repoId === r.id).length).join('  ')
         + '  合计 ' + owned + ' / ' + S.branches.length);

      // 跨仓库同名分支：本机若真存在，就是「必须靠 repoId 区分」的实证
      const byName = {};
      S.branches.forEach(b => { (byName[b.name] = byName[b.name] || []).push(b); });
      const crossDup = Object.keys(byName).filter(n => new Set(byName[n].map(b => b.repoId)).size > 1);
      ck(true, crossDup.length ? '存在跨仓库同名分支（已按 repoId 隔离）' : '本机没有跨仓库同名分支',
         crossDup.length ? crossDup.slice(0, 3).map(n => n + ' × ' + new Set(byName[n].map(b => b.repoId)).size + ' 个仓库').join('、')
                         : '两种情形走的是同一套 repoId 定位逻辑');

      // ── 6 分支台账：三态页签 + 仓库筛选（所有取数走同一口径）
      const probe = S.repos[0];
      go('branches');
      ck(document.querySelectorAll('.tabs .tab').length === 3, '分支状态就是三个页签',
         Array.from(document.querySelectorAll('.tabs .tab')).map(b => b.textContent.trim()).join(' / '));
      const tabHits = [];
      let tabOk = true;
      for (const k of STATUS_ORDER) {
        S.ui.fStatus = k; render();
        const n = S.branches.filter(b => b.status === k).length;
        const shown = view().indexOf('共 ' + n + ' 条') >= 0;
        if (!shown) tabOk = false;
        tabHits.push(STATUS[k].t + '=' + n + (shown ? '✓' : '✗'));
      }
      ck(tabOk, '页签切换后各自计数与实际分支数一致', tabHits.join('  '));
      S.ui.fStatus = 'ready'; render();
      ck(view().indexOf('全部状态') < 0 && document.getElementById('fRepo') !== null,
         '筛选栏支持按仓库筛选（状态已改为页签）');
      S.ui.repoFilter = probe.id; render();
      const expect = S.branches.filter(b => b.repoId === probe.id && b.status === S.ui.fStatus).length;
      ck(view().indexOf('共 ' + expect + ' 条') >= 0, '按仓库筛选生效', probe.name + ' → 共 ' + expect + ' 条');
      S.ui.repoFilter = ''; render();

      // ── 6b 删除分支（自建一条临时分支，只删它，不影响后面的断言）
      const tmp = { id: '__selftest_tmp__', repoId: probe.id, name: '__selftest_tmp__', title: '临时分支',
        desc: '', owner: '', status: 'ready', env: 'UAT', masterBase: '', masterBaseHow: '',
        lastCommitAt: '', releasedAt: '', lastFetchAt: '', modules: [], dependsOn: [], commits: [],
        artifacts: [], notes: '' };
      S.branches.push(tmp);
      const beforeN = S.branches.length;
      const removed = removeBranches([tmp.id]);
      ck(removed === 1 && S.branches.length === beforeN - 1 && !S.branches.some(b => b.id === tmp.id),
         '删除分支（含悬空依赖清理）', beforeN + ' → ' + S.branches.length + ' 条');
      render();

      // ── 6c 总览卡片 ↔ 侧栏「当前仓库 · 全局筛选」联动
      //      回归点：这个 <select> 曾经完全点不动 —— change 处理器开头用
      //      closest('[data-act]') 取元素为 null 就 return，而它没有 data-act。
      //      这里全程走真实 DOM 事件，不直接改 S.ui，才测得出这类问题。
      S.ui.repoFilter = ''; S.ui.view = 'dashboard'; render();
      const card = document.querySelector('[data-act="pick-repo"][data-id]');
      ck(!!card, '总览有可点的仓库卡片');
      if (card) {
        const pickId = card.dataset.id;
        card.click();
        await sleep(40);
        ck(S.ui.repoFilter === pickId, '总览点仓库卡片 → 全局筛选生效', pickId);
        let s1 = document.getElementById('repoFilter');
        ck(s1 && s1.value === pickId, '侧栏下拉同步显示为该仓库（不是「全部仓库」）',
           '下拉当前值 ' + (s1 ? (s1.value || '(全部)') : '无下拉'));
        // 从下拉切回「全部仓库」—— 这一步以前是死的
        s1.value = '';
        s1.dispatchEvent(new Event('change', { bubbles: true }));
        await sleep(40);
        ck(S.ui.repoFilter === '', '从下拉能切回「全部仓库」', '当前 ' + (S.ui.repoFilter || '(全部)'));
        // 再切到另一个仓库
        if (S.repos[1]) {
          let s2 = document.getElementById('repoFilter');
          s2.value = S.repos[1].id;
          s2.dispatchEvent(new Event('change', { bubbles: true }));
          await sleep(40);
          ck(S.ui.repoFilter === S.repos[1].id, '从下拉能切到另一个仓库', S.repos[1].name);
        }
        S.ui.repoFilter = ''; render();
      }

      // ── 6d 列表页状态「开关」：拨一下就在 待上线 / 已上线 之间切
      //      全程走真实 DOM 点击，不直接改 b.status —— 否则测不出开关有没有接上事件。
      const tbtn = id => document.querySelector('[data-act="st-toggle"][data-id="' + id + '"]');
      const swOn = el => el && el.getAttribute('aria-checked') === 'true' && el.dataset.on === '1';
      const rq = S.branches.find(b => b.status === 'ready');
      S.ui.view = 'branches'; S.ui.repoFilter = ''; S.ui.fStatus = 'ready'; render();
      const rqSw = rq ? tbtn(rq.id) : null;
      ck(!!rq && !!rqSw && rqSw.classList.contains('sw') && rqSw.getAttribute('role') === 'switch',
         '列表每行都是 role=switch 的开关（不再是按钮）',
         rqSw ? ('「' + rq.name + '」行上：' + rqSw.getAttribute('role') + ' aria-checked=' + rqSw.getAttribute('aria-checked')) : '缺失');
      ck(!!rqSw && !swOn(rqSw), '待上线 → 开关处于「关」', rqSw ? ('aria-checked=' + rqSw.getAttribute('aria-checked')) : '缺失');
      // 三态映射（纯函数）。★ 2026-10-14 用户拍板：「恢复」指的是恢复为**待上线**。
      // 旧实现是 `s==='released' ? 'ready' : 'released'`，把 abandoned 也送到了 released，
      // 和旧按钮上写的「↺ 恢复」正好相反 —— 说的是 A、做的是 B。
      ck(statusToggleTo('ready') === 'released'
         && statusToggleTo('released') === 'ready'
         && statusToggleTo('abandoned') === 'ready',
         '状态映射：待上线→已上线 / 已上线→待上线 / 已废弃→待上线',
         'ready→' + statusToggleTo('ready') + '  released→' + statusToggleTo('released')
         + '  abandoned→' + statusToggleTo('abandoned'));
      if (rq) {
        const trOf = id => { const el = tbtn(id); return el && el.closest('tr'); };
        // ★★ 这一段必须**同步**查，中间绝不能 await。
        //     toggleBranchStatus() 是同步函数 —— click() 返回时状态、class 都已经定了，
        //     根本不需要等。这里一 await 就让出了事件循环，那个 720ms 的延迟重绘就有机会
        //     插进来（主线程被阻塞时，已到期的定时器会挤在一起清仓，顺序不再可靠），
        //     断言就会变成「有时红有时绿」。2026-10-14 装机版就这么假红过一次。
        tbtn(rq.id).click();
        const up = getB(rq.id);
        ck(up.status === 'released', '拨一下：待上线 → 已上线', rq.name + ' → ' + STATUS[up.status].t);
        ck(up.releasedAt === todayStr(), '顺手把今天记成上线日', 'releasedAt=' + up.releasedAt);
        // ★★ 这条是 2026-10-14 用户报的「点一下，分支直接消失」的回归钉子。
        //     拨完的当口这一行**绝不能已经没了** —— 得留着把果冻播完、淡出之后再走。
        //     （修之前是 setBranchesStatus 里一把 render() 立刻重建，行当场被抹掉。）
        const trNow = trOf(rq.id);
        ck(!!trNow && trNow.classList.contains('row-out'),
           '拨完不当场消失：行还在、已进入淡出（不再被一把 render 抹掉）',
           trNow ? 'tr 仍在 DOM 且挂上了 .row-out' : 'tr 已经没了 —— 又退回「点一下直接消失」');
        const swNow = trNow && trNow.querySelector('.sw');
        const knNow = swNow && swNow.querySelector('.kn');
        const anNow = knNow ? getComputedStyle(knNow).animationName : '';
        ck(!!swNow && anNow === 'knOn',
           '被拨的那一颗挂了果冻关键帧（关→开走 knOn，不是硬跳）',
           'animation-name=' + JSON.stringify(anNow));
        // 什么时候走？**轮询**，别写死等待时长 —— 写死一个数就是在赌主线程的定时器精度
        ck(await waitFor(() => !trOf(rq.id), 5000),
           '果冻 + 淡出之后，这一行才移出当前「待上线」页签',
           trOf(rq.id) ? '5s 了还在 —— 说明延迟重绘没生效' : '已移出（延迟重绘按预期跑完）');
        // 切到「已上线」页签，同一行的开关应该翻到「开」
        S.ui.fStatus = 'released'; render();
        const b2 = tbtn(rq.id);
        ck(swOn(b2), '开关跟着状态翻到「开」（aria-checked / data-on 都对）',
           b2 ? ('aria-checked=' + b2.getAttribute('aria-checked') + ' data-on=' + b2.dataset.on) : '缺失（该分支不在已上线页签里？）');
        // 开关必须真的会动 —— 「灵动」不能只是嘴上说的
        if (b2) {
          const kn = b2.querySelector('.kn');
          const tp = kn ? getComputedStyle(kn).transitionProperty : '';
          const td = kn ? getComputedStyle(kn).transitionDuration : '';
          ck(!!kn && tp.indexOf('transform') >= 0 && parseFloat(td) >= 0.2,
             '滑块带过渡动画（不是硬跳）', 'transition=' + tp + ' / ' + td);
          b2.click();                     // 同样同步查，理由见上
          const dn = getB(rq.id);
          ck(dn.status === 'ready' && dn.releasedAt === '', '再拨一下：撤回为待上线，且清掉上线日',
             STATUS[dn.status].t + ' / releasedAt=' + JSON.stringify(dn.releasedAt));
          const knBack = b2.querySelector('.kn');
          ck((getComputedStyle(knBack).animationName || '') === 'knOff',
             '开→关走的是 knOff（另一个方向的关键帧）',
             'animation-name=' + JSON.stringify(getComputedStyle(knBack).animationName));
          await waitFor(() => !tbtn(rq.id), 5000);   // 等这颗的延迟重绘落地，别飘到后面的段落里
        }
      }
      // 三种状态各自的开 / 关 与 tooltip。这里**直接改模型再渲染**是对的 ——
      // 测的是「渲染成什么样」，点击路径上面 6d 已经用真实 DOM 走过了。
      // 关键点：已废弃也是「关」，但必须能和「待上线」区分（data-st 标记）；
      // tooltip 要由 statusToggleTo() 反推（旧文案在 abandoned 上是错的，见 index.html 注释）。
      (function () {
        const sample = S.branches.slice(0, 3);
        const keep = sample.map(b => b.status);
        const want = ['ready', 'released', 'abandoned'];
        const notes = [];
        let allOK = sample.length > 0;
        sample.forEach(function (b, i) {
          b.status = want[i];
          S.ui.fStatus = want[i]; S.ui.repoFilter = ''; render();
          const el = tbtn(b.id);
          if (!el) { notes.push(STATUS[want[i]].t + '=缺开关'); allOK = false; return; }
          const to = statusToggleTo(want[i]);
          const title = el.getAttribute('title') || '';
          const okOn = swOn(el) === (want[i] === 'released');
          const okTitle = title.indexOf('「' + STATUS[to].t + '」') >= 0;
          const okMark = el.dataset.st === want[i];
          if (!(okOn && okTitle && okMark)) allOK = false;
          notes.push(STATUS[want[i]].t + '=' + (okOn ? '开/关对' : '开关键错')
            + (okTitle ? '' : ' tooltip错') + (okMark ? '' : ' 标记错')
            + '「' + title + '」');
        });
        sample.forEach(function (b, i) { b.status = keep[i]; });      // 复原，别影响后面的断言
        ck(allOK, '三种状态的开/关、tooltip、data-st 标记都对',
           notes.join('  ') || '本机没有分支');
      })();
      // 已废弃拨一下 = 「恢复为待上线」。★ 这跟前面两种不一样：两边**都是「关」**，
      // 滑块位置根本不动 —— 要是只做位移动画，用户点完会以为没反应。
      // 所以这条专门验：状态真的回到 ready、上线日清掉、而且播的是「原地弹」的 knPulse。
      const abProbe = S.branches[2] || S.branches[0];
      if (abProbe) {
        const abKeep = abProbe.status, abKeepAt = abProbe.releasedAt;
        abProbe.status = 'abandoned'; abProbe.releasedAt = '2026-01-01';
        S.ui.view = 'branches'; S.ui.repoFilter = ''; S.ui.fStatus = 'abandoned'; render();
        const abEl = tbtn(abProbe.id);
        ck(!!abEl, '已废弃分支上也有开关', abEl ? abProbe.name : '缺失');
        if (abEl) {
          abEl.click();
          const abKn = abEl.querySelector('.kn');
          const abAn = abKn ? getComputedStyle(abKn).animationName : '';
          const abTr = abEl.closest('tr');
          ck(abProbe.status === 'ready' && abProbe.releasedAt === '' && abAn === 'knPulse'
             && !!abTr && abTr.classList.contains('row-out'),
             '已废弃拨一下：恢复为「待上线」+ 清掉上线日 + 原地弹一下（knPulse）',
             STATUS[abProbe.status].t + ' / releasedAt=' + JSON.stringify(abProbe.releasedAt)
             + ' / anim=' + JSON.stringify(abAn));
          await waitFor(() => !tbtn(abProbe.id), 5000);    // 等这颗的延迟重绘落地
        }
        abProbe.status = abKeep; abProbe.releasedAt = abKeepAt;   // 复原，别影响后面的断言
        S.ui.fStatus = 'ready'; render();
      }
      // 批量：勾选两条 → 一次标为已上线
      S.ui.fStatus = 'ready'; S.ui.repoFilter = ''; render();
      const two = S.branches.filter(b => b.status === 'ready').slice(0, 2).map(b => b.id);
      if (two.length === 2) {
        SelBranches.clear(); two.forEach(id => SelBranches.add(id));
        render();
        const batch = document.querySelector('[data-act="st-sel-ready"]');
        ck(!!batch, '勾选后出现「批量标为已上线」', batch ? batch.textContent.trim() : '缺失');
        if (batch) {
          batch.click();
          await sleep(60);
          ck(two.every(id => getB(id).status === 'released'), '批量标为已上线 2 条',
             two.map(id => getB(id).name + '=' + STATUS[getB(id).status].t).join('、'));
          ck(SelBranches.size === 0, '切换后自动清空勾选（不留看不见的选中）');
          setBranchesStatus(two, 'ready');   // 复原，后面断言按原状态跑
          await sleep(40);
        }
      } else {
        ck(true, '可勾选的待上线分支不足 2 条（跳过批量检查）');
      }
      S.ui.fStatus = 'ready'; render();

      // ── 7 物料类型维护
      const typeCount = S.typeDefs.length;
      modalType(null);
      document.getElementById('t-t').value = '灰度开关';
      document.getElementById('t-k').value = 'toggle';
      document.getElementById('t-sec').value = '3';
      saveType('');
      ck(S.typeDefs.length === typeCount + 1, '新增物料类型', typeCount + ' → ' + S.typeDefs.length);
      delType('toggle');
      ck(S.typeDefs.length === typeCount, '删除未被使用的类型');
      const used = S.typeDefs.find(t => S.branches.some(b => b.artifacts.some(a => a.type === t.k)));
      if (used) {
        delType(used.k);
        const t = document.getElementById('toast').textContent;
        ck(t.indexOf('还有') >= 0, '在用类型拒绝删除', used.k + ' → ' + t.trim());
      } else {
        ck(true, '本机没有在用类型（跳过拒删检查）', '');
      }

      // ── 8 物料内容实时读（git show，走异步桥 + 内存缓存）
      const hit = (() => {
        for (const b of S.branches) {
          const a = b.artifacts.find(x => x.filePath);
          if (a) return { b: b, a: a };
        }
        return null;
      })();
      if (hit) {
        const r1 = await artifactContent(hit.b, hit.a);
        const r2 = await artifactContent(hit.b, hit.a);
        ck(r1.ok && r1.text.length > 0, '物料内容实时读文件',
           hit.a.filePath + ' → ' + (r1.ok ? r1.text.length + ' 字符' : ('失败：' + r1.err)));
        ck(r2.text === r1.text, '第二次读走内存缓存（内容一致）',
           r1.ok ? r1.text.length + ' 字符' : '—');
      } else {
        ck(true, '本机没有带文件的物料（跳过实时读）', '');
      }

      // ── 9 生成上线文档（异步，含实时读）
      // 9a 标题形如「# 标题-上线准备（环境）」，三段骨架 + 按章节分组的清单
      const NL = String.fromCharCode(10);
      const withArts = S.branches.filter(b => b.artifacts.length);
      const sel = (withArts.length ? withArts : S.branches).slice(0, 2).map(b => b.id);
      const md = await buildDoc(sel, '自检上线单', 'PROD');
      ck(md.split(NL)[0] === '# 自检上线单-上线准备（PROD）', 'H1 形如「# 标题-上线准备（环境）」',
         md.split(NL)[0]);

      const SUB = ['### 分支', '### 执行进度总览', '### 一、涉及服务'];
      const missSub = SUB.filter(h => md.indexOf(h) < 0);
      ck(missSub.length === 0, '三段骨架齐全（分支 / 执行进度总览 / 涉及服务）',
         missSub.length ? ('缺：' + missSub.join('、')) : SUB.length + ' 段');
      ck((md.match(/```/g) || []).length % 2 === 0, '代码围栏成对',
         (md.match(/```/g) || []).length + ' 个');
      // 9a-2 旧的四张总览表必须消失（2026-12-08 改回手写模板，不要多余内容）
      const gone = ['## 一、上线总览', '### 1.1 上线信息', '### 1.2 涉及分支', '### 1.4 执行清单总览'];
      ck(gone.every(h => md.indexOf(h) < 0), '旧的总览四张表已去掉',
         gone.filter(h => md.indexOf(h) >= 0).join('、') || '四张表都不在了');

      // 9a-3 生成前那张确认清单要把「将包含哪些分支」逐条摊开（勾选残留最容易带错物料）
      const planBack0 = JSON.parse(JSON.stringify(S.ui.plan));
      S.ui.plan = { env: 'PROD', title: '自检上线单', sel: sel.slice() };
      const sum = planSummary();
      S.ui.plan = planBack0;
      ck(sum.indexOf('将生成上线文档：' + sel.length + ' 条分支') === 0
         && sel.every(id => sum.indexOf(repoName(getB(id).repoId) + ' / ' + getB(id).name) >= 0),
         '生成前先摊开清单（条数 / 仓库数 / 物料数 + 逐条分支）',
         sum.split(NL).join(' ｜ ').slice(0, 92));

      // 9b 空单（一条分支都没选）也要有骨架，并**明说**没有物料 —— 不留白、不静默缺节
      const md0 = await buildDoc([], '空单', 'UAT');
      ck(md0.split(NL)[0] === '# 空单-上线准备（UAT）' && md0.indexOf('### 执行进度总览') >= 0
         && md0.indexOf('本次所选分支都没有登记物料') >= 0,
         '空单也给出骨架 + 明确说明（不留白）',
         md0.split(NL)[0] + ' / 含「没有物料」说明');

      // 9c 分组 / 表格 / 归属 —— 用**内存夹具**测（两条分支分属两个仓库），测完摘干净。
      //    ★ 为什么不拿真实分支测：扫来的分支常常一条物料都没有，断言会落在**空文档**上。
      const rid = (S.repos[0] || {}).id || 'r-fx';
      S.repos.push({ id: '__sd_r2__', name: '夹具仓库二', kind: '后端', path: '',
        mainRef: '', currentBranch: '', branchCount: 0, remoteCount: 0, lastFetchAt: '', note: '' });
      const fx = (id, nm, repoId, mods, deps, list) => ({ id: id, repoId: repoId, name: nm, title: '夹具',
        owner: '', status: 'ready', env: 'PROD', masterBase: '529e755e069', masterBaseHow: 'merge-snapshot',
        lastCommitAt: '', releasedAt: '', lastFetchAt: '', modules: mods,
        dependsOn: deps, commits: [], notes: '', artifacts: list });
      S.branches.push(
        fx('__sd_a__', '__selftest_doc_a__', rid, ['svc-alpha', 'svc|beta'], ['__sd_b__'], [
          { id: 'da1', type: 'sql',   name: '建表 A', executed: true,  note: '先在 A 上执行', content: 'select 1' },
          // 模块名里故意塞一根竖线：mcell() 漏转义的话这张表会被撑成四列
          { id: 'da2', type: 'sql',   name: '建表 B', executed: false, note: '管道要转义',   content: 'select 2' },
          { id: 'da3', type: 'nacos', name: '配置 C', executed: false, note: '',             content: 'k: v' }
        ]),
        fx('__sd_b__', '__selftest_doc_b__', '__sd_r2__', ['svc|beta'], [], [
          { id: 'db1', type: 'sql', name: '建表 D', executed: false, note: '', content: 'select 4' }
        ]));
      // ★ 换行用 charCode 拼，不在 Swift 多行字符串里写转义序列（AGENTS.md 6.2 那个坑）
      const fmd = await buildDoc(['__sd_a__', '__sd_b__'], '夹具上线单', 'PROD');
      const one = await buildDoc(['__sd_b__'], '单仓库单', 'PROD');   // 无依赖的那条，验「单仓库/无依赖」两条退化
      const flines = fmd.split(NL), olines = one.split(NL);
      // 摘干净：D 段要拿 JS 的分支数跟 SQLite 对拍，留一条就红
      S.branches = S.branches.filter(x => x.id !== '__sd_a__' && x.id !== '__sd_b__');
      S.repos = S.repos.filter(x => x.id !== '__sd_r2__');

      const secLines = (arr, h) => {                     // 该 ### 到下一个 ## / ### 为止
        const i = arr.indexOf(h);
        if (i < 0) return [];
        for (let k = i + 1; k < arr.length; k++) if (/^#{2,3} /.test(arr[k])) return arr.slice(i + 1, k);
        return arr.slice(i + 1);
      };
      const trows = arr => arr.filter(s => s.indexOf('| ') === 0);
      const pipeN = s => (s.match(/(^|[^\\\\])\\|/g) || []).length;   // 被转义的竖线不算列分隔
      const BS = String.fromCharCode(92);                             // 反斜杠本身
      const tickOf = s => '`' + s + '`';

      // 9d 分支按仓库分组：一个仓库一个小节（#### N. 仓库名），一条分支一行
      const bSec = secLines(flines, '### 分支');
      const repoNames = bSec.filter(s => /^#### \\d+\\. /.test(s)).map(s => s.replace(/^#### \\d+\\. /, ''));
      ck(repoNames.join(',') === repoName(rid) + ',夹具仓库二',
         '分支按仓库分组（一个仓库一个小节）', repoNames.join(' / '));
      const bLines = bSec.filter(s => /^- `/.test(s));
      ck(bLines.length === 2 && bLines[0].indexOf('`__selftest_doc_a__`') > 0
         && bLines[0].indexOf('3 项物料') > 0 && bLines[1].indexOf('`__selftest_doc_b__`') > 0,
         '一条分支一行，带功能 / 物料数 / 状态', bLines.join(' / '));

      // 9e 依赖分支单列一节：只报名字 / 状态 / 基线，物料不在这里重复列
      const depSec = secLines(flines, '### 依赖分支');
      const depTxt = depSec.join(NL);
      ck(depTxt.indexOf(tickOf('__selftest_doc_b__')) >= 0 && depTxt.indexOf('夹具仓库二') >= 0
         && depTxt.indexOf('物料不重复列出') >= 0 && depTxt.indexOf('基线') >= 0,
         '依赖分支单列一节（名字 / 状态 / 基线）', (depSec[1] || '').slice(0, 70));
      ck(olines.indexOf('### 依赖分支') < 0, '没有依赖时不出「依赖分支」这一节');

      // 9f 涉及模块表：两列，内容 / 顺序来自分支登记的「涉及模块」，竖线被转义
      const svcRows = trows(secLines(flines, '### 一、涉及服务'));
      ck(svcRows.length === 4, '涉及模块表（2 个模块 → 表头 + 分隔 + 2 行）', svcRows.length + ' 行');
      ck(svcRows.every(s => pipeN(s) === 3), '涉及模块表每行 2 列（模块名的竖线被转义）',
         '逐行竖线数 ' + svcRows.map(pipeN).join(','));
      ck((svcRows[2] || '').indexOf(tickOf('svc-alpha')) >= 0
         && (svcRows[3] || '').indexOf(tickOf('svc' + BS + '|beta')) >= 0
         && (svcRows[2] || '').indexOf('登记于 ' + tickOf(repoName(rid) + '/__selftest_doc_a__')) >= 0,
         '涉及模块内容 / 顺序 / 登记来源都对',
         (svcRows[2] || '') + ' / ' + (svcRows[3] || ''));

      // 9g 执行进度总览与二/三/四明细**共用同一份序号**
      //    ★ 两处各自循环数一遍，早晚出现「总览 3.2、明细 3.1」这种错位。
      const noIn = (arr, re) => arr.map(s => (s.match(re) || [])[1]).filter(Boolean);
      const bulNo = noIn(flines, /^- \\[[ x]\\] (\\d+\\.\\d+)【/);
      const headNo = noIn(flines, /^#### \\[[ x]\\] (\\d+\\.\\d+)【/);
      ck(bulNo.join(',') === '2.1,2.2,2.3,3.1' && headNo.join(',') === bulNo.join(','),
         '总览清单序号 = 明细章序号（共用一份编号）',
         '总览 [' + bulNo.join(' ') + '] / 明细 [' + headNo.join(' ') + ']');

      // 9h 已执行 / 未执行分得开（发布后就是靠这份清单逐项勾选对账）
      ck(flines.some(s => /^- \\[x\\] 2\\.1【.*】建表 A$/.test(s))
         && flines.some(s => /^- \\[ \\] 2\\.2【.*】建表 B$/.test(s)),
         '清单用 [x] / [ ] 区分已执行与未执行', '夹具 da1 已执行、da2 未执行');

      // 9i 跨仓库合单才在明细标题尾巴补「仓库/分支」，单仓库文档与手写模板一致不带
      //    ★ 必须逐条对上：2.1 / 2.2 / 3.1 属 __sd_a__，2.3 属 __sd_b__。
      const heads = flines.filter(s => /^#### \\[[ x]\\] \\d+\\.\\d+【/.test(s));
      const tail = heads.map(s => s.indexOf(' — ') >= 0 ? s.slice(s.indexOf(' — ') + 3) : '');
      ck(heads.length === 4 && tail.join(',') === repoName(rid) + '/__selftest_doc_a__,'
         + repoName(rid) + '/__selftest_doc_a__,夹具仓库二/__selftest_doc_b__,'
         + repoName(rid) + '/__selftest_doc_a__',
         '跨仓库合单时明细标题补「仓库/分支」归属', tail.join(' / '));
      ck(olines.filter(s => /^#### \\[[ x]\\] \\d+\\.\\d+【/.test(s)).every(s => s.indexOf(' — ') < 0),
         '单仓库文档的明细标题不带仓库后缀（跟手写模板一致）');

      // 9j 明细用「**作用**：」带说明，旧的独立行不再出现
      ck(fmd.indexOf('**作用**：先在 A 上执行') >= 0, '明细条目用「**作用**：」带说明',
         '夹具 da1 的作用仍在');
      ck(fmd.indexOf('- 说明：') < 0 && fmd.indexOf('- 所属分支：') < 0
         && fmd.indexOf('- 涉及服务：') < 0, '明细条目不重复「说明 / 所属分支 / 涉及服务」独立行');

      // 9k 勾选是**全局**的：被仓库筛选挡住的那条也必须露面，否则「界面只勾了 1 条、生成出来 2 条」
      //    ★ 曾经的 bug：候选列表按仓库筛，计数/预览按筛选范围内算，而生成按 plan.sel 全量算 ——
      //      多出来的那条在界面上没有勾选框，用户根本取消不掉（develop-2.2.1 就是这么混进来的）。
      {
        const mkR = (id, nm) => ({ id: id, name: nm, kind: '后端', path: '', mainRef: '',
          currentBranch: '', branchCount: 0, remoteCount: 0, lastFetchAt: '', note: '' });
        const mkB = (id, nm, repoId) => ({ id: id, repoId: repoId, name: nm, title: '夹具',
          owner: '', status: 'ready', env: 'PROD', masterBase: '', masterBaseHow: '',
          lastCommitAt: '', releasedAt: '', lastFetchAt: '', modules: [],
          dependsOn: [], commits: [], notes: '', artifacts: [] });
        S.repos.push(mkR('__pk_ra__', '夹具仓库甲'), mkR('__pk_rb__', '夹具仓库乙'));
        S.branches.push(mkB('__pk_b1__', '__selftest_pick_1__', '__pk_ra__'),
                        mkB('__pk_b2__', '__selftest_pick_2__', '__pk_rb__'));
        const bak = { sel: S.ui.plan.sel.slice(), f: S.ui.repoFilter, v: S.ui.view };
        S.ui.plan.sel = ['__pk_b1__', '__pk_b2__'];
        S.ui.repoFilter = '__pk_ra__'; S.ui.view = 'release'; render();
        const h = view();
        const cnt = (s, sub) => s.split(sub).length - 1;
        const selAttr = id => 'data-act="plan-sel" data-id="' + id + '"';
        ck(h.indexOf('已勾选 · 不在当前仓库筛选里（1）') >= 0
           && cnt(h, selAttr('__pk_b2__')) === 1 && cnt(h, selAttr('__pk_b1__')) === 1,
           '仓库筛选挡住的已勾选分支单列出来（看得见才取消得掉）',
           '候选里 ' + cnt(h, selAttr('__pk_b1__')) + ' 个 / 隐藏区 ' + cnt(h, selAttr('__pk_b2__')) + ' 个勾选框');
        ck(h.indexOf('2 条分支') >= 0 && h.indexOf('覆盖 2 个仓库') >= 0,
           '「已选」按全量算，不按筛选范围内算', '界面显示 2 条分支 / 覆盖 2 个仓库');
        const sum = planSummary();
        ck(sum.indexOf('· 夹具仓库乙 / __selftest_pick_2__') >= 0
           && sum.indexOf('· 夹具仓库甲 / __selftest_pick_1__') >= 0,
           '生成前的确认清单与界面同源（列出全部已勾选分支）', sum.split(NL)[0]);
        S.ui.plan.sel = bak.sel; S.ui.repoFilter = bak.f; S.ui.view = bak.v;
        S.branches = S.branches.filter(x => x.id !== '__pk_b1__' && x.id !== '__pk_b2__');
        S.repos = S.repos.filter(x => x.id !== '__pk_ra__' && x.id !== '__pk_rb__');
        render();
      }

      // 9l 依赖分支下拉：按仓库分组、本仓库置顶、空标题不拼破折号、不出现台账里没有的分支
      //    ★ 曾经的 bug：直接 `S.branches.filter(x => x.id !== id)` 平铺所有仓库的所有分支，
      //      「master — / master —」两条一模一样、连仓库都看不出来，用户以为是幽灵分支。
      {
        const mkR2 = (id, nm) => ({ id: id, name: nm, kind: '后端', path: '', mainRef: '',
          currentBranch: '', branchCount: 0, remoteCount: 0, lastFetchAt: '', note: '' });
        const mkB2 = (id, nm, tt, repoId) => ({ id: id, repoId: repoId, name: nm, title: tt,
          owner: '', status: 'ready', env: 'PROD', masterBase: '', masterBaseHow: '',
          lastCommitAt: '', releasedAt: '', lastFetchAt: '', modules: [],
          dependsOn: [], commits: [], notes: '', artifacts: [] });
        S.repos.push(mkR2('__dp_ra__', '夹具仓库甲'), mkR2('__dp_rb__', '夹具仓库乙'));
        S.branches.push(mkB2('__dp_b1__', 'master', '', '__dp_ra__'),
                        mkB2('__dp_b2__', 'feature-a', '功能 A', '__dp_ra__'),
                        mkB2('__dp_b3__', 'master', '', '__dp_rb__'),
                        mkB2('__dp_b4__', 'dev-x', '功能 X', '__dp_rb__'));
        modalBranch('__dp_b1__');
        const dList = () => document.getElementById('depList');
        const dRows = () => Array.from(dList().querySelectorAll('.dprow'));
        const dRepos = () => Array.from(dList().querySelectorAll('.dprepo')).map(x => x.firstChild.textContent);
        const ids = dRows().map(r => r.dataset.id);
        ck(dRepos()[0] === '夹具仓库甲' && dRepos().indexOf('夹具仓库乙') > 0
           && ids.length === S.branches.length - 1 && ids.indexOf('__dp_b1__') < 0,
           '依赖选择器按仓库分组、本仓库排最前（当前分支自己不列）',
           '分组 [' + dRepos().join(' | ') + '] · ' + ids.length + ' 条 / 台账 ' + S.branches.length + ' 条');
        ck(ids.every(x => S.branches.some(b2 => b2.id === x)), '选择器里没有台账外的分支',
           ids.length ? (ids.length + ' 条全部对得上台账') : '一条都没有');
        ck(((dRows().find(r => r.dataset.id === '__dp_b3__') || {}).textContent || '').trim() === 'master',
           '功能标题为空时只剩分支名（不拼悬空的「— 」）',
           '空标题那行 → 「' + (((dRows().find(r => r.dataset.id === '__dp_b3__') || {}).textContent) || '').trim() + '」');
        // 搜索：走真实 input 事件，验的是「打字 → 列表收窄」这条链路
        const qd = document.getElementById('depQ');
        qd.value = 'dev-x';
        qd.dispatchEvent(new Event('input', { bubbles: true }));
        const hitIds = dRows().map(r => r.dataset.id);
        qd.value = '';
        qd.dispatchEvent(new Event('input', { bubbles: true }));
        ck(hitIds.join(',') === '__dp_b4__' && dRows().length === ids.length,
           '搜索框按分支名 / 功能 / 仓库过滤，清空后恢复全部',
           '搜「dev-x」→ [' + hitIds.join(',') + ']，清空 → ' + dRows().length + ' 条');
        // 勾选 → chip → 点 × 移除
        (dRows().find(r => r.dataset.id === '__dp_b4__') || {}).click();
        const chipTxt = document.getElementById('depChips').textContent || '';
        const pickedOk = depPick.join(',') === '__dp_b4__' && chipTxt.indexOf('夹具仓库乙/dev-x') >= 0;
        const xBtn = document.querySelector('#depChips [data-act="dep-rm"]');
        if (xBtn) xBtn.click();
        ck(pickedOk && depPick.length === 0
           && (document.getElementById('depChips').textContent || '').indexOf('还没有选依赖分支') >= 0,
           '点一行 = 选中并出 chip，点 chip 上的 × 能移除',
           'chip → 「' + chipTxt.trim() + '」；移除后 ' + depPick.length + ' 条');
        // 分支多时：列表自己滚，不把弹窗撑爆（用户原话「这个分支太多时，选择框有问题」）
        const bulk = [];
        for (let i = 0; i < 40; i++) bulk.push(mkB2('__dp_x' + i + '__', 'bulk-' + i, '', '__dp_ra__'));
        S.branches = S.branches.concat(bulk);
        modalBranch('__dp_b1__');
        const box = dList();
        ck(box && box.clientHeight <= 195 && box.scrollHeight > box.clientHeight + 40
           && dRows().length === S.branches.length - 1,
           '分支多时列表内部滚动（高度封顶 190，不撑破弹窗）',
           dRows().length + ' 条 → 可视 ' + (box ? box.clientHeight : 0) + 'px / 内容 ' + (box ? box.scrollHeight : 0) + 'px');
        S.branches = S.branches.filter(x => x.id.indexOf('__dp_x') !== 0);
        closeModal();
        S.branches = S.branches.filter(x => x.id.indexOf('__dp_b') !== 0);
        S.repos = S.repos.filter(x => x.id.indexOf('__dp_r') !== 0);
      }

      // 9m 新建分支默认落在「当前筛选的仓库」
      //    ★ 2026-12-11 用户报的真 bug：这里原先写死 S.repos[0]，在 sales 视图里点新建，
      //      分支被静默挂到仓库列表第一条，物料也跟着走；切回 sales 筛选就整条「消失」。
      //      数据一条没丢，是挂错了爹。
      {
        const mkR3 = (id, nm) => ({ id: id, name: nm, kind: '后端', path: '', mainRef: '',
          currentBranch: '', branchCount: 0, remoteCount: 0, lastFetchAt: '', note: '' });
        S.repos.push(mkR3('__nr_ra__', '夹具仓库丙'), mkR3('__nr_rb__', '夹具仓库丁'));
        const fb = { f: S.ui.repoFilter, v: S.ui.view, d: S.ui.detail };
        S.ui.repoFilter = '__nr_rb__';
        modalBranch(null);
        const sel = document.getElementById('f-repoId');
        const selTxt = sel && sel.options[sel.selectedIndex] ? sel.options[sel.selectedIndex].textContent : '';
        ck(!!sel && sel.value === '__nr_rb__', '新建分支默认选中当前筛选的仓库', '默认 → ' + (selTxt || '弹窗没出来'));
        document.getElementById('f-name').value = '__nr_b1__';
        document.getElementById('f-title').value = '默认仓库校验';
        saveBranch('');
        const nb = S.branches.find(x => x.name === '__nr_b1__');
        ck(!!nb && nb.repoId === '__nr_rb__', '不改下拉直接保存 → 分支挂在筛选仓库下',
           nb ? (repoName(nb.repoId) + ' / ' + nb.name) : '没建出来');
        S.branches = S.branches.filter(x => x.name !== '__nr_b1__');
        S.repos = S.repos.filter(x => x.id.indexOf('__nr_r') !== 0);
        S.ui.repoFilter = fb.f; S.ui.view = fb.v; S.ui.detail = fb.d;
        render();
      }

      // 9n 拉取只补齐本分支改动的涉及模块（模块名来自 pom artifactId），不自动登记物料
      //    ★ 2026-12-25 用户要求：拉取别把本地配置等改动当物料，只把本分支改动模块补进「涉及模块」；
      //      同日再修：模块不能拿顶层目录名（会出 portal-ops），要按最近 pom.xml 的 artifactId。
      {
        const fb4 = { id: '__am_b__', repoId: '__am_r__', name: 'dev-x', title: '', owner: '',
          status: 'ready', env: 'UAT', masterBase: '', masterBaseHow: '', lastCommitAt: '',
          releasedAt: '', lastFetchAt: '', modules: ['order'], dependsOn: [], commits: [],
          notes: '', artifacts: [] };
        const got = applyBranchModules(fb4, ['coupon', 'coupon', '', '  nacos ', 'coupon']);
        ck(got.join(',') === 'coupon,nacos' && fb4.modules.join(',') === 'coupon,nacos',
           '涉及模块按本次改动重写：去重、去空名、旧的不实模块被清掉',
           '新增 → [' + got.join(',') + '] · modules → ' + fb4.modules.join(','));
        ck(fb4.artifacts.length === 0, '补模块不产生物料', 'artifacts=' + fb4.artifacts.length);
        const again = applyBranchModules(fb4, ['coupon', 'nacos']);
        ck(again.length === 0 && fb4.modules.join(',') === 'coupon,nacos',
           '同一模块重复拉取不会重复追加', '第二次新增 [' + again.join(',') + '] · modules=' + fb4.modules.join(','));
        const keep = applyBranchModules(fb4, []);
        ck(keep.length === 0 && fb4.modules.join(',') === 'coupon,nacos',
           '本次没算出模块时不把已有涉及模块清空', 'modules=' + fb4.modules.join(','));
        const fb5 = { modules: [], artifacts: [] };
        ingestArtifacts(fb5, [{ path: 'portal-ops/portal-admin/portal-admin-service/src/A.java',
          module: 'portal-admin-service', status: 'M', type: 'other' }]);
        ck(fb5.modules.join(',') === 'portal-admin-service' && fb5.artifacts[0].filePath.indexOf('portal-ops') === 0,
           '物料入库用 pom artifactId 当模块（不拿顶层目录 portal-ops）', 'modules=' + fb5.modules.join(','));
      }

      // ── 10 真实拉取（走后台串行队列，界面不冻）
      //     远端不可达（不在内网 / 凭据过期）是环境问题，记 SKIP 而不是 FAIL ——
      //     否则每次离线跑自检都会看到一条假失败。
      const fpRepo = S.repos.find(r => r.path);
      if (fpRepo) {
        const t0 = Date.now();
        const fr = await doFetchRepo(fpRepo.id);
        const ms = Date.now() - t0;
        if (fr && fr.ok === true) {
          ck(true, '真实 git fetch 成功',
             fpRepo.name + ' remoteCount=' + (fr.remoteCount || 0) + '，用时 ' + ms + 'ms（主线程未被冻住）');
        } else {
          const err = String((fr && fr.err) || '');
          const head = err.slice(0, 140);
          const nety = /unable to access|SSL_ERROR|Could not resolve|Connection refused|Connection reset|timed out|Authentication failed|could not read Username|Repository not found/i.test(err);
          if (nety) cks('真实 git fetch 跳过（远端当下不可达）', fpRepo.name + ' → ' + head);
          else ck(false, '真实 git fetch 成功', fpRepo.name + ' → ' + head + '（用时 ' + ms + 'ms）');
        }
      } else {
        cks('真实 git fetch 跳过', '没有带路径的仓库');
      }

      // ── 11 导出 JSON（从 SQLite 读回再序列化）
      const ex = await window.ledgerBridge.call('exportJson', {});
      ck(!!ex && !!ex.path, '导出数据 JSON', ex ? ex.path : '无');

      // ── 11b 所有视图都不许出现落盘路径（需求：存储路径不上界面）
      //      含侧栏页脚与数据条 —— 它们不在 #view 里，单独查。
      const leaks = [];
      const BADTXT = ['ledger.db', 'Application Support', '/Users/'];
      const hasLeak = h => BADTXT.some(s => h.indexOf(s) >= 0);
      ['dashboard', 'repos', 'branches', 'artifacts', 'release', 'types', 'settings'].forEach(k => {
        S.ui.view = k; render();
        if (hasLeak(view())) leaks.push(k);
      });
      const sfEl = document.getElementById('sideFoot');
      const dbEl = document.getElementById('dataBar');
      if (sfEl && (hasLeak(sfEl.textContent || '') || hasLeak(sfEl.innerHTML))) leaks.push('侧栏页脚');
      if (dbEl && hasLeak(dbEl.innerHTML)) leaks.push('数据条');
      ck(leaks.length === 0, '所有视图都不展示落盘路径',
         leaks.length ? ('泄漏：' + leaks.join('、')) : '7 个视图 + 侧栏页脚 + 数据条都干净');

      // ── 11c 数据与设置：版本显示 + 检查更新；旧的「数据存储」卡片已停用
      S.ui.view = 'settings'; render();
      const stSet = view();                 // #view 里没有数据条，数据条要单独取
      const stTxt = document.getElementById('view').textContent;   // 注释节点不计入 textContent
      const bar = document.getElementById('dataBar').innerHTML;
      ck(stSet.indexOf('检查更新') >= 0, '设置页有「检查更新」');
      ck(!!APP_VERSION && stSet.indexOf('v' + APP_VERSION) >= 0, '设置页显示当前版本',
         APP_VERSION || '（外壳没注入 __LEDGER_VERSION）');
      ck(stTxt.indexOf('运行时') < 0 && stTxt.indexOf('落盘方式') < 0,
         '旧的「数据存储」卡片已停用', '设置页渲染出来不再有「运行时 / 落盘方式」');
      ck(bar.indexOf('本机 SQLite') >= 0 && bar.indexOf('改动自动落盘') < 0,
         '数据条留在设置页，且不再写「改动自动落盘」');
      S.ui.view = 'dashboard'; render();
      ck(document.getElementById('dataBar').innerHTML.trim() === '',
         '非设置页不显示数据条', '数据条只在「数据与设置」出现');
      // 侧栏页脚：2026-12-25 起左下角显示当前版本号（覆盖 10-14 的清空要求）
      const sfNow = document.getElementById('sideFoot');
      const sfTxt = sfNow ? (sfNow.textContent || '').trim() : '(无元素)';
      const sfDisp = sfNow ? getComputedStyle(sfNow).display : '(无元素)';
      ck(!!APP_VERSION && sfTxt === 'v' + APP_VERSION && sfDisp !== 'none',
         '左下角显示当前版本号', '文本=' + JSON.stringify(sfTxt) + ' display=' + sfDisp);

      // ── 11d 分支台账筛选行：搜索框 / 仓库下拉 必须等高同基线
      //      WebKit 的 <select> 走原生外观，**不认作者写的 line-height**，
      //      而 <input> 会吃 body 的 14px/1.6 → 天生比 select 高。
      //      光靠同一套 padding 治不好，靠这条断言钉住（改 CSS 前先看它报的数）。
      S.ui.view = 'branches'; render();
      (function () {
        const want = [['搜索框', 'q'], ['仓库下拉', 'fRepo']];
        const els = want.map(w => [w[0], document.getElementById(w[1])]);
        const miss = els.filter(e => !e[1]).map(e => e[0]);
        if (miss.length) { ck(false, '筛选行控件齐全', '缺：' + miss.join('、')); return; }
        const r = els.map(e => e[1].getBoundingClientRect());
        const hs = r.map(x => x.height), ts = r.map(x => x.top);
        const dh = Math.max.apply(null, hs) - Math.min.apply(null, hs);
        const dt = Math.max.apply(null, ts) - Math.min.apply(null, ts);
        ck(dh < 1.5 && dt < 1.5, '筛选行控件等高对齐（搜索框 / 仓库下拉）',
           els.map((e, i) => e[0] + ' ' + hs[i].toFixed(1) + 'px@' + ts[i].toFixed(1)).join(' / '));
      })();

      // ── 11e 搜索框的 IME（中文输入法）组字保护
      //      回归护栏：组字期间**绝不能**被 render() 换掉那个 <input>。
      //      render() 是 `#view.innerHTML = VIEWS[v]()` —— 整块重建，
      //      换了元素输入法的组字上下文就断，已经拼出来还没上屏的拼音会落到框里
      //      （真实症状：打出来是 ggogongonggong'dgong'dagong'dan工单）。
      //      这里用合成的 composition 事件把那条路径走一遍。
      (function () {
        S.ui.view = 'branches'; S.ui.q = ''; render();
        const before = document.getElementById('q');
        if (!before) { ck(false, '搜索框存在（IME 组字保护的前置）', '没找到 #q'); return; }
        before.dispatchEvent(new Event('compositionstart', { bubbles: true }));
        before.value = 'gong';                                     // 模拟"拼音已拼好、还没上屏"
        before.dispatchEvent(new Event('input', { bubbles: true }));
        const same = document.getElementById('q') === before;
        ck(same, '组字期间不重建搜索框（拼音不会被写进输入框）',
           same ? '组字中元素未被替换' : '组字中元素被 render() 换掉了 —— 拼音会落进框里');
        before.dispatchEvent(new Event('compositionend', { bubbles: true }));
        const after = document.getElementById('q');
        ck(!!after && after !== before && after.value === 'gong' && S.ui.q === 'gong',
           '组字结束后整词一次性应用',
           'input=' + (after ? JSON.stringify(after.value) : 'null')
             + ' / S.ui.q=' + JSON.stringify(S.ui.q));
        S.ui.q = ''; render();                                     // 复原，别污染后面的落盘核对
      })();

      // ── 11f 物料卡片拖动排序
      //      两层一起测：① dropIndex 的下标换算 —— 最容易写错、肉眼又完全看不出来的地方；
      //      ② 从 dragstart 到 drop 全走合成事件，命中的是真实的事件委托。
      //      顺序最终有没有落库，由 D 段读 SQLite 核对（末尾 meta 里带的 artBid / artIds）。
      //      ★ 自建一条临时分支来测，不动真实扫来的分支 —— 免得把后面的断言搅乱。
      let dragB = null;
      (function () {
        dragB = { id: '__selftest_drag__', repoId: (S.repos[0] || {}).id || '', name: '__selftest_drag__',
          title: '拖动排序自检', desc: '', owner: '', status: 'ready', env: 'UAT',
          masterBase: '', masterBaseHow: '', lastCommitAt: '', releasedAt: '', lastFetchAt: '',
          modules: [], dependsOn: [], commits: [], notes: '',
          artifacts: [
            // ★ 'ga' 特意带一行备注：真实卡片有备注 / 正文预览时会被撑到 2~3 行，
            //   抓手「居中 vs 贴顶」的差别只有这样才量得出来 —— 单行卡片里两者重合，
            //   断言会变成假绿（第一版就是这么漏的，A/B 时才发现）。
            { id: 'ga', type: 'sql', name: 'A', note: '一行备注，用来把卡片撑到两行高', content: '', executed: false },
            { id: 'gb', type: 'sql', name: 'B', note: '', content: '', executed: false },
            { id: 'gc', type: 'sql', name: 'C', note: '', content: '', executed: false }
          ] };
        S.branches.push(dragB);
        S.ui.view = 'detail'; S.ui.detail = dragB.id; render();

        const cardN = Array.prototype.slice.call(document.querySelectorAll('#view .artcard'));
        const gripN = Array.prototype.slice.call(document.querySelectorAll('#view .artcard > .grip[draggable="true"]'));
        ck(cardN.length === 3 && gripN.length === 3, '每张物料卡片都有一个可拖的抓手',
           cardN.length + ' 张卡片 / ' + gripN.length + ' 个抓手');
        ck(cardN.length === 3 && !cardN.some(function (c) { return c.draggable; }),
           '卡片本体不可拖（否则框里的正文没法用鼠标选中）');
        if (cardN.length !== 3 || gripN.length !== 3) return;

        // 抓手要和勾选框同一行。这条是回归护栏：第一版写成 align-items:center，
        // 卡片一有备注/正文预览就被撑高，字形被居中的第二行去了 —— 看上去像备注行的小圆点。
        (function () {
          const cb = cardN[0].querySelector('input[type="checkbox"]');
          if (!cb) { ck(false, '抓手与勾选框同行', '卡片里找不到勾选框'); return; }
          const rg = document.createRange();
          rg.selectNodeContents(gripN[0]);
          const bg = rg.getBoundingClientRect(), bb = cb.getBoundingClientRect();
          const midG = (bg.top + bg.bottom) / 2, midB = (bb.top + bb.bottom) / 2;
          ck(Math.abs(midG - midB) <= 3, '抓手与勾选框同行对齐（不会掉到第二行）',
             '抓手中点 ' + midG.toFixed(1) + ' / 勾选框 ' + midB.toFixed(1)
             + '，差 ' + Math.abs(midG - midB).toFixed(1) + 'px');
          ck(bg.left < bb.left, '抓手在勾选框左侧',
             '抓手 left=' + bg.left.toFixed(1) + ' / 勾选框 left=' + bb.left.toFixed(1));
        })();

        // ① 落点换算。不裸测下标 —— 直接断言「换完之后是什么顺序」：
        //    dropIndex 返回的是「摘除后再插入」的目标位，裸下标肉眼很难判定对错
        //    （第一版断言就是这么写错的：误以为 C 拖到 A 下半部分该得 0，实际是 1）。
        const orderAfter = function (from, hover, below) {
          const arr = [0, 1, 2];
          const to = Math.max(0, Math.min(2, dropIndex(from, hover, below)));
          const x = arr.splice(from, 1)[0];
          arr.splice(to, 0, x);
          return arr.join('');
        };
        ck(orderAfter(0, 2, false) === '102' && orderAfter(0, 2, true) === '120'
           && orderAfter(2, 0, false) === '201' && orderAfter(2, 0, true) === '021'
           && orderAfter(1, 1, false) === '012' && orderAfter(1, 1, true) === '012'
           && orderAfter(0, 0, false) === '012' && orderAfter(0, 0, true) === '012',
           '落点换算：拖到哪就落在哪，拖回自己身上一律不动',
           'A→C上=BAC A→C下=BCA C→A上=CAB C→A下=ACB 原地=ABC');

        const seq = function () { return dragB.artifacts.map(function (a) { return a.id; }).join(','); };
        const tEl = document.getElementById('toast');

        // ② 拖到自己身上：不画落点线（否则是「有线却不会发生」的假承诺），顺序也不该动
        if (tEl) tEl.textContent = '';
        gripN[0].dispatchEvent(new MouseEvent('dragstart', { bubbles: true }));
        const r0 = cardN[0].getBoundingClientRect();
        const y0 = r0.bottom - 2;                                 // 落在自己下半部分（最容易踩的一格）
        cardN[0].dispatchEvent(new MouseEvent('dragover', { bubbles: true, clientY: y0 }));
        ck(document.querySelectorAll('#view .artcard.drop-line').length === 0,
           '拖到自己身上不画落点线（不留「有线却没动」的假承诺）');
        cardN[0].dispatchEvent(new MouseEvent('drop', { bubbles: true, clientY: y0 }));
        ck(seq() === 'ga,gb,gc' && (!tEl || tEl.textContent === ''),
           '拖回原位时顺序不动、也不弹提示',
           seq() + ' / toast=' + JSON.stringify(tEl ? tEl.textContent : ''));

        // ③ 真拖一次：把 A 拖到 C 的下半部分 → 应该落到末尾
        gripN[0].dispatchEvent(new MouseEvent('dragstart', { bubbles: true }));
        const rC = cardN[2].getBoundingClientRect();
        const yC = rC.bottom - 2;                                 // 落在 C 的下半部分
        cardN[2].dispatchEvent(new MouseEvent('dragover', { bubbles: true, clientY: yC }));
        cardN[2].dispatchEvent(new MouseEvent('drop', { bubbles: true, clientY: yC }));
        ck(seq() === 'gb,gc,ga', '拖到末位后数组顺序正确', 'ga,gb,gc → ' + seq());
        ck(document.querySelectorAll('#view .artcard.dragging').length === 0
           && document.querySelectorAll('#view .artcard.drop-line').length === 0,
           '放下后拖动痕迹清干净（.dragging / 指示线都没残留）');
        const dom = Array.prototype.map.call(document.querySelectorAll('#view .artcard'),
                                             function (c) { return c.dataset.art; }).join(',');
        ck(dom === 'gb,gc,ga', '重绘后卡片顺序与数据一致', dom);
        const c0 = document.querySelectorAll('#view .artcard')[0];
        const num0 = c0 ? ((c0.querySelector('.mono.mini') || {}).textContent || '') : '';
        const nm0 = c0 ? ((c0.querySelector('.nm') || {}).textContent || '') : '';
        ck(num0 === '2.1' && nm0 === 'B', '章序号跟着新顺序重排（与生成文档的物料口径一致）',
           JSON.stringify(num0 + ' ' + nm0) + '（期望 "2.1 B"）');

        dragProbe = { bid: dragB.id, ids: seq() };                 // 交给 D 段核对落库
      })();

      // ── 11g 扫描根目录的显示：CFG.root 可能是**对象**（历史脏数据）
      //      根因（2026-10-14 定位）：Swift 的 pickDir 走 pickDirectory(title:)，
      //      返回的是 Git.inspectRepo(path) 的**整个对象** {path,name,isRepo,main,current,branchCount}，
      //      而 JS 的 pick-root 处理器曾经直接 `CFG.root = p` 把对象存了下去。
      //      模板里 String(对象) 就渲染成「[object Object]」，而且「保存根目录」会把这个
      //      假字符串再写回去一遍。修法：读取口统一 rootPath()、写入口只取 .path、
      //      启动时 fixRoot() 迁移一次。
      //      ★ 沙箱库里的 CFG.root 一直是字符串，所以**必须直接调 fixRoot()** 才测得到那条迁移路径。
      (function () {
        ck(rootPath('/a/b') === '/a/b' && rootPath({path:'/a/b'}) === '/a/b'
           && rootPath(null) === '' && rootPath(undefined) === '' && rootPath(42) === ''
           && rootPath({}) === '' && rootPath('') === '',
           'rootPath() 把对象 / 非字符串都归一成字符串路径',
           '字符串→原样 · {path}→取 path · null/undefined/数字/空对象→空串');

        const keep = CFG.root;
        CFG.root = {path:'/tmp/bl-selftest', name:'bl-selftest', isRepo:true,
                    main:'main', current:'main', branchCount:2};
        S.ui.view = 'settings'; render();
        const inp = document.getElementById('cfgRoot');
        const got = inp ? inp.value : '(无输入框)';
        ck(got === '/tmp/bl-selftest' && view().indexOf('[object Object]') < 0,
           'CFG.root 是对象时设置页也显示真路径（不再是 [object Object]）',
           'input.value=' + JSON.stringify(got));
        ck(fixRoot() === true && CFG.root === '/tmp/bl-selftest',
           'fixRoot() 能把历史脏数据迁移成字符串（返回 true = 真的修过）',
           'CFG.root 对象 → ' + JSON.stringify(CFG.root));
        ck(fixRoot() === false, '已经是字符串时 fixRoot() 不再重复写库', '返回 false');
        CFG.root = keep; S.ui.view = 'dashboard'; render();
      })();

      // ── 11h 物料「一键复制原文」
      //      ① 自检里必须**接管 copy()**：真跑 MAC.post('copy') 会写进「用户的系统剪贴板」，
      //         跑一次自检就把用户剪贴板里的东西顶掉 —— 测试不该有这种副作用。
      //         拦在 JS 层记下「被复制了什么」，那本来也正是要断言的东西。
      //         （能不能真写进 NSPasteboard 是 Swift 那个 case "copy" 的职责，copy-doc 早就在用。）
      //      ② 必须覆盖「读不到原文」那条路：绝不能把「（读取失败：…）」这种提示当原文复制走
      //         —— 用户贴到别处才发现是句报错，典型的假成功。
      //      ③ 夹具**不落库**：只在内存里 push、测完 pop，全程不调 render()。
      //         因为 D 段有一条断言是「所有物料的 content 都必须为空」（git 扫来的正文不写库），
      //         而这里要测的恰恰是「复制有正文的物料」，得给夹具一份 content —— 落库就会把那条断言搞红。
      await (async function () {
        // ★ 这里必须写「两个反斜杠 + n」：harness 是 Swift 的多行字符串字面量，
        //   「单个反斜杠 + n」会被 **Swift 先解成真换行**，注进 JS 就变成字符串里的裸换行 → 语法错误。
        //   （注释里也不能出现裸的反斜杠转义序列，同样会被 Swift 解掉、把注释截断成裸代码；
        //     连单独一个反斜杠都会被 Swift 判成非法转义、直接编译不过。）
        const BODY = '-- 自检用\\nSELECT 1 FROM dual;\\n';
        const bid = '__selftest_copy__';
        const tk = (S.typeDefs[0] || { k: 'sql' }).k;
        const fb = { id: bid, repoId: (S.repos[0] || {}).id || '', name: bid, title: '', desc: '',
          owner: '', status: 'ready', env: 'UAT', masterBase: '', masterBaseHow: '',
          lastCommitAt: '', releasedAt: '', lastFetchAt: '', modules: [], dependsOn: [],
          commits: [], notes: '', artifacts: [
            { id: 'cpa1', type: tk, name: '有正文的', note: '', content: BODY, executed: false },
            { id: 'cpa2', type: tk, name: '没正文的', note: '', content: '', executed: false },
            { id: 'cpa3', type: tk, name: '读不到的', note: '', content: '',
              filePath: '__no_such_file__.sql', executed: false }
          ] };
        S.branches.push(fb);

        // 不 render()：把 artifactPreview 的输出挂进一个临时容器来测。
        // 事件委托挂在 document 上、按 [data-act] 找目标，所以脱离 #view 也照样能被点击命中。
        // 用 left:-9999px 而不是 display:none —— 要能量到真实高度（工具条可见性那条断言）。
        const box = document.createElement('div');
        box.style.cssText = 'position:absolute;left:-9999px;top:0;width:780px';
        fb.artifacts.forEach(function (a) { box.innerHTML += artifactPreview(fb, a); });
        document.body.appendChild(box);

        const btn = function (aid) {
          return box.querySelector('[data-act="copy-art"][data-aid="' + aid + '"]');
        };
        const det = function (aid) {
          const bt = btn(aid);
          return bt ? bt.closest('details') : null;
        };

        ck(!!btn('cpa1') && !!btn('cpa3') && !btn('cpa2'),
           '有正文 / 有文件路径的物料都带「复制原文」按钮，两样都没有的不渲染预览块',
           'cpa1=' + (btn('cpa1') ? '有' : '缺') + ' cpa3=' + (btn('cpa3') ? '有' : '缺')
           + ' cpa2=' + (btn('cpa2') ? '多余' : '无（对）'));
        const meta1 = (det('cpa1') || {}).querySelector
          ? det('cpa1').querySelector('.cbar .mini') : null;
        ck(!!meta1 && meta1.textContent.indexOf('3 行') >= 0
           && meta1.textContent.indexOf(BODY.length + ' 字符') >= 0,
           '工具条先说清要复制多少（行数 / 字符数），不是只有一个光按钮',
           meta1 ? meta1.textContent.trim() : '缺 .cbar .mini');
        ck(!!det('cpa1') && det('cpa1').open === false,
           '预览块默认仍是折叠的（没被顺手改开）', 'open=' + (det('cpa1') ? det('cpa1').open : '无'));

        // ★ 接管 copy()。先自证拦得住 —— 否则后面几条就是在测空气。
        const realCopy = window.copy;
        let got = null, tip = null, calls = 0;
        window.copy = function (s, t) {
          calls++; got = String(s); tip = t;
          toast(t || '已复制到剪贴板');            // 复现真 copy() 的提示，好一起断言
        };
        copy('__probe__');
        ck(calls === 1 && got === '__probe__',
           '自检已接管 copy()：不会真的去写用户的系统剪贴板',
           calls === 1 ? '拦到了' : '★ 没拦住 —— 后面几条都在测空气');
        calls = 0; got = null; tip = null;
        const tEl = document.getElementById('toast');
        const tmsg = function () { return tEl ? tEl.textContent : ''; };

        // ① 有正文的：复制到的必须是**一字不差**的原文（换行 / 缩进 / 尾部空行都在）
        if (tEl) tEl.textContent = '';
        btn('cpa1').click();
        await sleep(0);                          // 只是等这串 microtask 跑完，不是赌时间
        ck(calls === 1 && got === BODY,
           '点一下就把完整原文复制走（一字不差）',
           '收到 ' + JSON.stringify(got) + ' / 期望 ' + JSON.stringify(BODY));
        ck(String(tip).indexOf('3 行') >= 0 && String(tip).indexOf(String(BODY.length)) >= 0,
           '复制后的提示说清了复制的是什么、多少行', JSON.stringify(String(tip)));
        // ★ 这条钉的是**结构**，不是「点一下试试」。
        //   我第一版写的是「点击后 details.open 仍为 false」，A/B 一注入（把按钮挪进 summary）
        //   才发现它**是假绿的** —— 实测 WebKit 里点 <summary> 内的 <button> 不会触发开合，
        //   合成 click 根本测不出问题；而真实鼠标（mousedown 路径）在某些实现下是会 toggle 的。
        //   与其赌浏览器的实现细节，不如把「按钮不在 summary 里」直接钉死：
        //   不在里面，就不可能连带开合。
        const bt1 = btn('cpa1');
        ck(!!bt1 && !bt1.closest('summary'),
           '复制按钮在 details 内部、<summary> 之外（点它不可能连带开合预览块）',
           bt1 ? (bt1.closest('summary') ? '★ 在 summary 里' : 'summary 外') : '缺按钮');

        // ② ★ 读不到原文时不复制。直接 await 这个 async 函数，不去猜它要跑多久
        //    （此前踩过：断言里 sleep(一个写死的数) 会变成 flaky，见 AGENTS 6.4）。
        calls = 0; got = null;
        if (tEl) tEl.textContent = '';
        await copyArtifact(bid, 'cpa3');
        ck(calls === 0 && /没取到|读取失败|没记录本地路径/.test(tmsg()),
           '读不到原文时**不复制**，并说明原因（绝不把错误提示当原文塞进剪贴板）',
           'copy 调用 ' + calls + ' 次 / toast=' + JSON.stringify(tmsg()));

        // ③ 没有正文的物料同理：不能把空串复制走（用户会以为是「内容丢了」）
        calls = 0; got = null;
        if (tEl) tEl.textContent = '';
        await copyArtifact(bid, 'cpa2');
        ck(calls === 0 && tmsg().length > 0, '没有正文的物料点了也不会复制空串',
           'copy 调用 ' + calls + ' 次 / toast=' + JSON.stringify(tmsg()));

        // ④ 展开后工具条真的可见，而且**不跟着正文一起滚**
        //    （正文有几万字、pre 自带 max-height+scroll，工具条若在 pre 里就找不着了）
        const d1 = det('cpa1');
        if (d1) {
          d1.open = true;
          const bar = d1.querySelector('.cbar');
          const pre1 = d1.querySelector('pre');
          ck(!!bar && bar.getBoundingClientRect().height > 0,
             '展开后「复制原文」工具条真的可见（不是 display:none）',
             '高度 ' + (bar ? bar.getBoundingClientRect().height.toFixed(1) : '—') + 'px');
          ck(!!bar && !!pre1 && bar.parentNode === pre1.parentNode
             && bar.compareDocumentPosition(pre1) === Node.DOCUMENT_POSITION_FOLLOWING,
             '工具条是正文 pre 的**兄弟**节点、且在它之前（不随 pre 内部滚动跑掉）',
             'bar 与 pre 同级，bar 在前');
          d1.open = false;
        }

        // ⑤ 生成上线文档时同理：读不到原文**不能**把错误提示当正文塞进代码块。
        //    这条守着 buildDoc 里那个改动 —— 以前 `L.push(body)` 推的是字符串，
        //    现在 artifactContent 返回的是对象，忘了改就会把「[object Object]」写进文档，
        //    和设置页那个 bug 是同一类（对象被当字符串用）。夹具还在内存里，正好复用。
        const doc = await buildDoc([bid], '自检复制段', 'PROD');
        ck(doc.indexOf('SELECT 1 FROM dual;') >= 0,
           '有正文的物料在文档里照常落成代码块',
           doc.indexOf('SELECT 1 FROM dual;') >= 0 ? '含原文片段' : '★ 文档里没有原文');
        ck(doc.indexOf('未取到原文') >= 0 && doc.indexOf('[object Object]') < 0,
           '读不到原文时文档里写的是告示行，不是把错误提示当正文（也没漏出 [object Object]）',
           '告示行 ×' + (doc.split('未取到原文').length - 1) + ' / [object Object] ×'
           + (doc.split('[object Object]').length - 1));
        // 取告示行那一段用来展示。这里不写正则里的 [^ 换行 ] ——
        // 那个转义序列会被 Swift 先解掉、把正则从中间断开（这个 harness 的经典坑，见上面 BODY 那条）。
        const notice = (doc.split(String.fromCharCode(10))
          .find(function (s) { return s.indexOf('未取到原文') >= 0; }) || '').slice(0, 70);
        ck(notice.indexOf('⚠️ 未取到原文：') >= 0 && doc.indexOf('no_such_file') >= 0,
           '告示行说明了是哪一条、为什么没取到（用户能据此去查）',
           notice);

        // 收尾：把 copy 还给原函数、清掉夹具与那条「读不到」的负缓存
        window.copy = realCopy;
        document.body.removeChild(box);
        S.branches = S.branches.filter(function (x) { return x.id !== bid; });
        clearContentCache();
        calls = 0;
      })();

      // ── 11i 弹窗的关闭路径：点遮罩能关，但在弹窗里编辑 / 拖选文字**不能**被误关
      //    用户 2026-10-15 报：「物料弹窗的关闭会受到弹窗中输入框中编辑或者复制粘贴影响」。
      //    根因：click 的目标是 mousedown / mouseup 的**最近公共祖先** —— 在输入框里按下、
      //    鼠标划出对话框、在遮罩上松手，click 的 target 就成了 #mask，「点遮罩关闭」被误触发。
      //    ★ 这条断言钉的是「按下不在遮罩上的 click 不许关弹窗」这个**我自己的守卫**，
      //      不是去模拟浏览器的 click 目标计算 —— 合成事件复现不了那个规则（见 6.4 那几条）。
      (function () {
        const maskN = document.getElementById('mask');
        const dlgN = document.getElementById('dlg');
        const bb2 = S.branches.find(function (x) { return x.artifacts && x.artifacts.length; }) || S.branches[0];
        if (!bb2) { cks('弹窗关闭路径（跳过）', '沙箱里一条分支都没有'); return; }

        modalArtifact(bb2.id, null);
        const ta2 = document.getElementById('a-content');
        ck(!maskN.classList.contains('hide') && !!ta2, '物料弹窗能打开、内容框在',
           'mask 可见=' + String(!maskN.classList.contains('hide')) + ' / 内容框=' + String(!!ta2));
        if (!ta2) { closeModal(); return; }

        // ① 编辑 / 拖选：按下在输入框里、click 落到遮罩上 —— 必须**不关**
        ta2.value = '-- 自检里的编辑内容';
        ta2.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
        maskN.dispatchEvent(new MouseEvent('click', { bubbles: true }));
        ck(!maskN.classList.contains('hide') && ta2.value === '-- 自检里的编辑内容',
           '在内容框里按下、松手落到遮罩上，弹窗不被误关（拖选文字 / 复制粘贴时最常见）',
           'mask 可见=' + String(!maskN.classList.contains('hide'))
           + ' / 框里内容还在=' + String(ta2.value === '-- 自检里的编辑内容'));

        // ①b 反方向同理：在遮罩上按下、拖到弹窗里松手，也不该算「点外面」
        maskN.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
        dlgN.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
        maskN.dispatchEvent(new MouseEvent('click', { bubbles: true }));
        ck(!maskN.classList.contains('hide'), '在遮罩上按下、松手落到弹窗里，弹窗也不被误关',
           'mask 可见=' + String(!maskN.classList.contains('hide')));

        // ② 真正的「点遮罩关闭」必须还能用 —— 别为了修 bug 把关闭本身改没了
        maskN.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
        maskN.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
        maskN.dispatchEvent(new MouseEvent('click', { bubbles: true }));
        ck(maskN.classList.contains('hide'), '按下 + 松手都在遮罩上 → 照常关闭',
           'mask 隐藏=' + String(maskN.classList.contains('hide')));

        // ③ 弹窗里那几个按钮照旧能关（修的是遮罩那条路径，别把按钮带坏）
        modalArtifact(bb2.id, null);
        const xBtn = dlgN.querySelector('header [data-act="close"]');
        if (xBtn) xBtn.click();
        ck(maskN.classList.contains('hide'), '点弹窗头部的「关闭」按钮能关掉弹窗',
           '按钮=' + String(!!xBtn) + ' / mask 隐藏=' + String(maskN.classList.contains('hide')));

        closeModal();                                    // 收尾：后面还有全屏截图
        ck(maskN.classList.contains('hide'), '收尾：弹窗已复位（不留到截图里）');
      })();

      // ── 11j 弹窗右下角拉缩（用户 2026-10-15：「弹窗需支持从右下角拉缩大小」）
      //    ★ 先说清这条测试的天花板：dispatchEvent 的 clientX/clientY 是我们自己给的，
      //      「手柄跟着鼠标走」那部分是浏览器的事、也复现不了。断言钉的是**我自己的算式**
      //      （宽高 = 起始 rect + 鼠标位移、按可视区夹紧）和**收尾**（松手 / 窗口外松手 / 失焦），
      //      以及「拉高了内容框要跟着长」这个用户真正在意的结果。
      await (async function () {
        const maskN = document.getElementById('mask');
        const dlgN = document.getElementById('dlg');
        const bb3 = S.branches.find(function (x) { return x.artifacts && x.artifacts.length; }) || S.branches[0];
        if (!bb3) { cks('弹窗拉缩（跳过）', '沙箱里一条分支都没有'); return; }

        const mk = (t, o) => new MouseEvent(t, Object.assign({ bubbles: true, cancelable: true }, o));
        const rs = () => dlgN.getBoundingClientRect();
        const rd = () => document.body.classList.contains('rzdrag');

        modalArtifact(bb3.id, null);
        const hd = dlgN.querySelector('.rsz');
        ck(!maskN.classList.contains('hide') && !!hd, '弹窗右下角有拉缩手柄',
           'mask 可见=' + String(!maskN.classList.contains('hide')) + ' / 手柄=' + String(!!hd));
        if (!hd) { closeModal(); return; }
        ck(!dlgN.classList.contains('rz') && !dlgN.style.width,
           '刚打开的弹窗是默认尺寸（上一次拉过的尺寸不带过来）',
           'rz=' + String(dlgN.classList.contains('rz')) + ' / 行内宽=' + JSON.stringify(dlgN.style.width));

        // ⓪ 结构：内容框得挪进 .gbox、与 .frm 平级 —— 只有这样「拉大弹窗」才知道该长谁。
        //    顺带看着「表单字段一个不少」：我把这段 HTML 挪过位置，少一个闭合 div 是不会报错的，
        //    只会静悄悄地把字段挤到网格外面去。
        const frm0 = dlgN.querySelector('.frm'), gb0 = dlgN.querySelector('.gbox');
        ck(!!frm0 && !!gb0 && gb0.parentNode === frm0.parentNode && !!gb0.querySelector('label')
           && dlgN.querySelectorAll('#a-type, #a-name, #a-note, #a-content').length === 4,
           '物料弹窗结构：内容框在 .gbox 里（与 .frm 平级），四个字段一个不少',
           'gbox=' + String(!!gb0) + ' / 同一父节点=' + String(!!frm0 && !!gb0 && gb0.parentNode === frm0.parentNode)
           + ' / 字段数=' + dlgN.querySelectorAll('#a-type, #a-name, #a-note, #a-content').length
           + ' / 有 label=' + String(!!(gb0 && gb0.querySelector('label'))));

        // ① 按住手柄 → 进入拉缩态；拖 120 / 80 → 宽高各自跟这么多
        const r0 = rs();
        hd.dispatchEvent(mk('mousedown', { clientX: r0.right, clientY: r0.bottom, button: 0 }));
        ck(dlgN.classList.contains('rz') && rd(),
           '按住手柄进入拉缩态（尺寸交给行内 style、光标变斜双箭头）',
           'rz=' + String(dlgN.classList.contains('rz')) + ' / rzdrag=' + String(rd()));
        document.dispatchEvent(mk('mousemove', { clientX: r0.right + 120, clientY: r0.bottom + 80, buttons: 1 }));
        const r1 = rs();
        ck(Math.abs(r1.width - r0.width - 120) <= 1 && Math.abs(r1.height - r0.height - 80) <= 1,
           '往右下拖 120 / 80：宽高各自 +120 / +80',
           Math.round(r0.width) + 'x' + Math.round(r0.height) + ' → ' + Math.round(r1.width) + 'x' + Math.round(r1.height));

        // ② 同一次拖拽里继续往下 150：内容框必须跟着长 —— 这是「拉高只有空白」的反例。
        //    判据用**相对量**（弹窗长多少、框就得长多少），这样万一窗口矮到把上限夹了也不会误报。
        const ta3 = document.getElementById('a-content');
        const taH0 = ta3.getBoundingClientRect().height;
        document.dispatchEvent(mk('mousemove', { clientX: r0.right + 120, clientY: r0.bottom + 230, buttons: 1 }));
        const r2 = rs(), taH1 = ta3.getBoundingClientRect().height;
        const grew = r2.height - r1.height;
        ck(grew > 0 && (taH1 - taH0) >= grew - 20,
           '拉高时「内容」框跟着一起长（弹窗长多少它就长多少，不是拉高只多一片空白）',
           '弹窗 +' + Math.round(grew) + '（' + Math.round(r1.height) + ' → ' + Math.round(r2.height) + '）'
           + ' / 内容框 ' + Math.round(taH0) + ' → ' + Math.round(taH1));

        // ③ 松手 → 退出；之后再动鼠标尺寸不许再变
        document.dispatchEvent(mk('mouseup', {}));
        ck(!rd(), '松手退出拉缩态（光标复原）', 'rzdrag=' + String(rd()));
        const r3 = rs();
        document.dispatchEvent(mk('mousemove', { clientX: r0.right + 500, clientY: r0.bottom + 500, buttons: 1 }));
        const r4 = rs();
        ck(Math.abs(r4.width - r3.width) <= 1 && Math.abs(r4.height - r3.height) <= 1,
           '松手之后再动鼠标，尺寸不再变', Math.round(r3.width) + ' → ' + Math.round(r4.width));

        // ④ 兜底：在窗口外松手（mouseup 收不到）→ mousemove 里看按键状态收尾
        const live4 = (function () {
          const r = rs();
          hd.dispatchEvent(mk('mousedown', { clientX: r.right, clientY: r.bottom, button: 0 }));
          const was = rd();
          document.dispatchEvent(mk('mousemove', { clientX: 5, clientY: 5, buttons: 0 }));
          return was;
        })();
        ck(live4 && !rd(),
           '在窗口外松手（收不到 mouseup）也能收尾 —— 否则会卡在「松手了还跟着动」',
           '拖拽中=' + String(live4) + ' / 之后 rzdrag=' + String(rd()));

        // ⑤ 上限：拖到天边 → 夹在可视区里（.mask 左右 16px、上下 46px 的边距留着）
        const capW = Math.max(DLG_MIN_W, window.innerWidth - 32);
        const capH = Math.max(DLG_MIN_H, window.innerHeight - 92);
        const live5 = (function () {
          const r = rs();
          hd.dispatchEvent(mk('mousedown', { clientX: r.right, clientY: r.bottom, button: 0 }));
          document.dispatchEvent(mk('mousemove', { clientX: 99999, clientY: 99999, buttons: 1 }));
          return rd();
        })();
        const r5 = rs();
        ck(live5 && Math.abs(r5.width - capW) <= 1 && Math.abs(r5.height - capH) <= 1
           && r5.right <= window.innerWidth && r5.bottom <= window.innerHeight,
           '拖到天边：夹到可视区上限，不会拉出窗口（更不会出现 99999 这种尺寸）',
           '拉到 ' + Math.round(r5.width) + 'x' + Math.round(r5.height)
           + '（上限 ' + Math.round(capW) + 'x' + Math.round(capH)
           + '）· 右下角 ' + Math.round(r5.right) + ',' + Math.round(r5.bottom)
           + ' 窗口 ' + window.innerWidth + 'x' + window.innerHeight);

        // ⑥ 下限：往回拖到底 → 保底 420 × 240，不会拉成一条缝
        document.dispatchEvent(mk('mousemove', { clientX: -99999, clientY: -99999, buttons: 1 }));
        const r6 = rs();
        ck(Math.abs(r6.width - Math.min(DLG_MIN_W, window.innerWidth)) <= 1
           && Math.abs(r6.height - Math.min(DLG_MIN_H, window.innerHeight)) <= 1,
           '往回拖到底也只到保底尺寸 420 × 240（不会拉成一条缝）',
           '拉到 ' + Math.round(r6.width) + 'x' + Math.round(r6.height));
        document.dispatchEvent(mk('mouseup', {}));

        // ⑦ 另一个「跟着长」的落点：上线文档预览弹窗（.body.grow 的直接子 textarea）。
        //    这条同时钉住选择器：CSS 里写的是 `.dlg.rz .body.grow > textarea`，
        //    谁把 class 名字改了、或者把 textarea 又套一层 div，这里立刻红。
        const planBack = JSON.parse(JSON.stringify(S.ui.plan));
        S.ui.plan = { env: 'PROD', title: '自检上线单', sel: [bb3.id] };
        await modalDoc();
        const doN = document.getElementById('docOut');
        const dhd = dlgN.querySelector('.rsz');
        const hitSel = !!doN && doN.matches('.body.grow > textarea');
        let dGrew = 0, dTa0 = 0, dTa1 = 0;
        if (doN && dhd) {
          const dr0 = rs();
          dhd.dispatchEvent(mk('mousedown', { clientX: dr0.right, clientY: dr0.bottom, button: 0 }));
          const b0 = rs().height; dTa0 = doN.getBoundingClientRect().height;   // 基线取在进入拉缩态之后，量的才是纯拖拽增量
          document.dispatchEvent(mk('mousemove', { clientX: dr0.right, clientY: dr0.bottom + 100, buttons: 1 }));
          dGrew = rs().height - b0; dTa1 = doN.getBoundingClientRect().height;
          document.dispatchEvent(mk('mouseup', {}));
        }
        ck(hitSel && dGrew > 0 && (dTa1 - dTa0) >= dGrew - 20,
           '文档预览弹窗的内容框也命中「跟着长」那条选择器，+100 高度跟着长',
           'matches=' + String(hitSel) + ' / 弹窗 +' + Math.round(dGrew)
           + ' / 内容框 ' + Math.round(dTa0) + ' → ' + Math.round(dTa1));
        closeModal();
        S.ui.plan = planBack;

        // ⑧ 关掉再打开：尺寸回默认，手柄要重新挂上（弹窗内容是整块 innerHTML 换的）
        modalArtifact(bb3.id, null);
        ck(!dlgN.classList.contains('rz') && !dlgN.style.width && !dlgN.style.height
           && !!dlgN.querySelector('.rsz'),
           '关掉再打开：尺寸回默认、手柄重新挂上（openModal 每次重建）',
           'rz=' + String(dlgN.classList.contains('rz')) + ' / 行内=' + JSON.stringify(dlgN.style.width + '/' + dlgN.style.height)
           + ' / 手柄=' + String(!!dlgN.querySelector('.rsz')));

        closeModal();                                    // 收尾：后面还有全屏截图
        ck(maskN.classList.contains('hide'), '收尾：拉缩过的弹窗已复位（不留到截图里）');
      })();

      // ── 12 提交落盘，交给 Swift 侧读回核对「真的进了 SQLite」
      S.ui.view = 'dashboard';
      S.ui.plan.title = '自检上线单';
      render();
      await sleep(400);
      ck(true, '数据已提交给 SQLite', S.branches.length + ' 条分支 / ' + S.repos.length + ' 个仓库');
      // 给外壳用的结构化摘要：D 段拿它跟 SQLite 里读回来的数对拍，
      // 这样断言不用写死「≥3 个仓库 / ≥20 条分支」这种跟具体机器绑定的数字。
      out.push({ meta: true, repos: S.repos.length, branches: S.branches.length,
                 artBid: dragProbe.bid, artIds: dragProbe.ids });

      // ── 13 改名后的数据迁移（2026-10-15 BranchLedger → BranchDeck）
      //     数据安全相关，所以四条路径都铺：正常搬 / 再搬一次（幂等）/
      //     没有旧目录 / 旧库是坏文件（必须回滚，绝不把坏库当空台账跑）。
      //     ★ 全部跑在临时目录上，种子库只用当前 BRANCH_LEDGER_DB 指的沙箱库，
      //       **绝不碰真实台账** —— 与 BRANCH_LEDGER_DB 本身同一个思路。
      if (MAC) {
        const mg = await MAC.call('selftestMigrate', {});
        ck(String(mg.fresh).indexOf('migrated ') === 0 && /repo=\\d+/.test(String(mg.fresh)),
           '改名迁移：旧目录的库搬到新目录（-wal / -shm 一起搬，未合并的事务不丢）',
           String(mg.fresh));
        // ★ 上面那条只看「搬成功了」。这条才钉住「**几个文件都搬**」——
        //   只拷 .db 而漏了 -wal 时，新库照样能开、行数也可能刚好对得上，
        //   「搬成功」看着还是绿的（沙箱库的 WAL 可能恰好是空的，所以拿源文件清单对拍）。
        ck(JSON.stringify(mg.copiedFiles) === JSON.stringify(mg.srcFiles),
           '改名迁移：源目录有几个文件就搬几个（一个不漏）',
           '源 ' + JSON.stringify(mg.srcFiles) + ' → 搬了 ' + JSON.stringify(mg.copiedFiles));
        ck(mg.again === 'already',
           '改名迁移：再跑一次不动手（幂等，不会覆盖已经搬好的库）', String(mg.again));
        ck(mg.noLegacy === 'no-legacy',
           '改名迁移：没有旧目录时什么都不做（不报错、也不建个空库）', String(mg.noLegacy));
        ck(mg.garbage === 'verify-failed' && mg.rolledBack === true,
           '改名迁移：旧库是坏文件 → 验账不过就撤掉新目录，绝不把坏库当空台账',
           'garbage=' + String(mg.garbage) + ' · 新目录已清空=' + String(mg.rolledBack));
      }

      // ── 14 启动数据现读（2026-10-23 数据丢失回归）
      //     以前启动数据被烤进 WKUserScript（window.__LEDGER_BOOT）。那份快照在
      //     建 WKWebView 时就定死了，而 WKUserScript 每次页面加载都会重跑一遍 ——
      //     ⌘R 重载后页面拿到的还是启动瞬间的旧值，紧接着 boot 的 render()→save()
      //     把它整表写回库，启动后新增的仓库 / 物料被当场抹掉（实测丢过一整条仓库）。
      //     现在改成 boot 回桥现读，这里钉住四件事：快照没了、现读拿得到最新、
      //     boot 那条 render 不落库、读失败时不覆盖。
      if (MAC) {
        ck(window.__LEDGER_BOOT === undefined,
           '启动快照已移除（__LEDGER_BOOT）—— 否则页面重载会拿旧快照覆盖库',
           'typeof=' + typeof window.__LEDGER_BOOT);
        ck(window.__LEDGER_CONFIG === undefined,
           '启动配置快照已移除（__LEDGER_CONFIG）', 'typeof=' + typeof window.__LEDGER_CONFIG);
        // 现读必须拿到「刚写进去」的状态，而不是启动那一刻的快照
        const q0 = S.ui.q;
        const marker = 'selftest-fresh-read-' + Date.now();
        S.ui.q = marker; render();                       // 先落库
        const reread = await MAC.call('loadState', {});
        ck((reread.ui || {}).q === marker,
           '回桥现读拿到的是刚落库的状态（不是启动快照）', 'ui.q=' + String((reread.ui || {}).q));
        // boot 那条 render 不允许落库：刚从库里读出来就写回去是空转，还会盖掉并发写入
        S.ui.q = 'should-not-hit-disk';
        render(false);
        const noSave = await MAC.call('loadState', {});
        ck((noSave.ui || {}).q !== 'should-not-hit-disk',
           'render(false) 只重绘不落库', '磁盘 ui.q=' + String((noSave.ui || {}).q));
        S.ui.q = q0; render();                           // 恢复原状并落库
        await sleep(400);                                // 等这条 save 真的写完，别让 D 段读到中间态
      }

    } catch (e) {
      ck(false, '自检脚本异常', (e && e.message) ? e.message : String(e));
    }
    return out;
    """
}
