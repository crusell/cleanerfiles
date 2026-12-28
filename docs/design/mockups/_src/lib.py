"""Shared CSS, icons and components for the Cleaner File Manager static mockups.
Design mockups only. Not production code. Run build.py to regenerate the HTML files."""

CSS = r"""
*{box-sizing:border-box;margin:0;padding:0}
body{font:13px/1.35 -apple-system,"SF Pro Text",system-ui,"Helvetica Neue",Arial,sans-serif;background:#16171a;color:#d8d8dc;padding:32px;-webkit-font-smoothing:antialiased}
.page>h1{font-size:20px;font-weight:600;color:#fff}
.page>p.note{color:#a0a0a8;max-width:1100px;margin:6px 0 4px}
.page>ul.note{color:#a0a0a8;max-width:1100px;margin:4px 0 18px 18px}
.page>h2{font-size:12px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;color:#8a8a92;margin:22px 0 8px}
.light{--content:#ffffff;--alt:rgba(0,0,0,.028);--chrome:#f5f5f6;--under:#ececee;--label:rgba(0,0,0,.86);--label2:rgba(0,0,0,.52);--label3:rgba(0,0,0,.28);
 --sep:rgba(0,0,0,.10);--sep2:rgba(0,0,0,.16);--accent:#007aff;--sel:#0064e1;--selfg:#fff;--selin:#dcdce0;--fill:rgba(0,0,0,.06);--fill2:rgba(0,0,0,.10);
 --glass:rgba(255,255,255,.62);--glassside:rgba(238,239,243,.78);--glassthick:rgba(246,246,248,.90);--gborder:rgba(255,255,255,.85);--gstroke:rgba(0,0,0,.07);
 --gshadow:0 1px 1.5px rgba(0,0,0,.07),0 6px 18px rgba(0,0,0,.09);--field:#fff;--group:rgba(0,0,0,.035);--folder:#3ea0f7;--green:#28a745;--orange:#f08a00;--red:#e5342a;--yellow:#d9a400;
 --term:#fbfbfc;--termfg:#1d1d1f;--wall:radial-gradient(900px 600px at 15% 10%,#bcd7ff,transparent 60%),radial-gradient(800px 600px at 90% 90%,#ffd3c2,transparent 60%),linear-gradient(135deg,#dfe8f6,#eef0f4);--scrim:rgba(0,0,0,.16);--winstroke:rgba(0,0,0,.18)}
.dark{--content:#1d1d1f;--alt:rgba(255,255,255,.03);--chrome:#252527;--under:#2a2a2d;--label:rgba(255,255,255,.88);--label2:rgba(255,255,255,.56);--label3:rgba(255,255,255,.27);
 --sep:rgba(255,255,255,.09);--sep2:rgba(255,255,255,.16);--accent:#0a84ff;--sel:#0059d1;--selfg:#fff;--selin:#444448;--fill:rgba(255,255,255,.08);--fill2:rgba(255,255,255,.14);
 --glass:rgba(70,70,76,.55);--glassside:rgba(44,44,48,.80);--glassthick:rgba(42,42,46,.92);--gborder:rgba(255,255,255,.16);--gstroke:rgba(0,0,0,.4);
 --gshadow:0 1px 1.5px rgba(0,0,0,.35),0 6px 18px rgba(0,0,0,.35);--field:rgba(255,255,255,.07);--group:rgba(255,255,255,.045);--folder:#4aa8ff;--green:#32d158;--orange:#ff9f0a;--red:#ff453a;--yellow:#ffd60a;
 --term:#161618;--termfg:#e6e6ea;--wall:radial-gradient(900px 600px at 15% 10%,#1d3a6b,transparent 60%),radial-gradient(800px 600px at 90% 90%,#5a2a3a,transparent 60%),linear-gradient(135deg,#14161c,#1c1d22);--scrim:rgba(0,0,0,.42);--winstroke:rgba(255,255,255,.14)}
/* Increase Contrast + Reduce Transparency: glass becomes opaque, separators and strokes strengthen */
.light.ic{--glass:#fff;--glassside:#f0f0f2;--glassthick:#f6f6f8;--gborder:rgba(0,0,0,.55);--gstroke:rgba(0,0,0,.55);--sep:rgba(0,0,0,.38);--sep2:rgba(0,0,0,.6);--label2:rgba(0,0,0,.74);--label3:rgba(0,0,0,.55);--accent:#0040dd;--sel:#0040dd;--selin:#c2c2c8;--gshadow:none;--alt:rgba(0,0,0,.05)}
.dark.ic{--glass:#2c2c30;--glassside:#242428;--glassthick:#2a2a2e;--gborder:rgba(255,255,255,.6);--gstroke:rgba(255,255,255,.6);--sep:rgba(255,255,255,.4);--sep2:rgba(255,255,255,.62);--label2:rgba(255,255,255,.8);--label3:rgba(255,255,255,.58);--accent:#409cff;--sel:#2b7ff5;--selin:#5a5a60;--gshadow:none;--alt:rgba(255,255,255,.06)}
.stage{position:relative;padding:54px 44px 44px;margin:0 0 26px;border-radius:14px;width:max-content;background:var(--wall);overflow:hidden}
.stage>.tag{position:absolute;left:16px;top:14px;font-size:11px;font-weight:600;letter-spacing:.05em;text-transform:uppercase;color:var(--label2)}
.win{position:relative;width:1280px;height:780px;border-radius:22px;overflow:hidden;background:var(--chrome);color:var(--label);box-shadow:0 0 0 .5px var(--winstroke),0 28px 70px rgba(0,0,0,.34)}
svg.i{flex:none;stroke:currentColor;fill:none;stroke-width:1.35;stroke-linecap:round;stroke-linejoin:round;vertical-align:middle}
svg.i .f{fill:currentColor;stroke:none}
.c-folder{color:var(--folder)}.c2{color:var(--label2)}.c3{color:var(--label3)}.c-acc{color:var(--accent)}.c-green{color:var(--green)}.c-orange{color:var(--orange)}.c-red{color:var(--red)}
.mono{font-family:"SF Mono",ui-monospace,Menlo,monospace;font-size:12px}
.num{font-variant-numeric:tabular-nums}
/* sidebar + inspector: Liquid Glass (regular), floating, inset 8pt */
.sidebar,.inspector{position:absolute;top:8px;bottom:8px;border-radius:16px;background:var(--glassside);border:.5px solid var(--gborder);box-shadow:0 0 0 .5px var(--gstroke),var(--gshadow);backdrop-filter:blur(30px) saturate(1.6);z-index:3}
.sidebar{left:8px;width:204px;padding:50px 8px 8px}
.inspector{right:8px;width:252px;padding:14px}
.lights{position:absolute;left:14px;top:15px;display:flex;gap:8px}.lights i{width:12px;height:12px;border-radius:50%;display:block}
.lights i:nth-child(1){background:#ff5f57}.lights i:nth-child(2){background:#febc2e}.lights i:nth-child(3){background:#28c840}
.sb-h{font-size:11px;font-weight:600;color:var(--label2);padding:10px 8px 4px}
.sb-i{display:flex;align-items:center;gap:7px;height:28px;padding:0 8px;border-radius:8px;font-size:13px;white-space:nowrap}
.sb-i.on{background:var(--fill2)}
.sb-i .r{margin-left:auto;display:flex;align-items:center;gap:6px}
.dot{width:7px;height:7px;border-radius:50%;display:inline-block;flex:none}.dot.ok{background:var(--green)}.dot.warn{background:var(--orange)}.dot.err{background:var(--red)}.dot.off{border:1.2px solid var(--label3)}
.main{position:absolute;left:220px;right:0;top:0;bottom:0;display:flex;flex-direction:column;background:var(--content)}
.main.insp{right:268px}
/* toolbar: glass item groups floating over content, no hard separator (scroll edge effect) */
.toolbar{height:52px;flex:none;display:flex;align-items:center;gap:10px;padding:0 12px;background:linear-gradient(var(--content) 70%,transparent)}
.g{display:flex;align-items:center;height:32px;border-radius:16px;padding:0 3px;background:var(--glass);border:.5px solid var(--gborder);box-shadow:0 0 0 .5px var(--gstroke),var(--gshadow)}
.tb{min-width:32px;height:26px;display:flex;align-items:center;justify-content:center;border-radius:13px;padding:0 7px;gap:5px;font-size:12px;font-weight:500}
.tb.on{background:var(--fill2)}
.g.tint{background:var(--accent);color:#fff;border-color:rgba(255,255,255,.3)}
.ttl{display:flex;flex-direction:column;line-height:1.2;margin:0 6px;min-width:60px;flex:0 1 auto;overflow:hidden}.ttl b{font-size:14px;font-weight:650;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.ttl span{font-size:11px;color:var(--label2);white-space:nowrap}
.sp{flex:1}
.search{width:170px;gap:6px;padding:0 10px;color:var(--label2);font-size:13px}
.ring{width:16px;height:16px;border-radius:50%;background:conic-gradient(var(--accent) var(--p,40%),var(--fill2) 0);-webkit-mask:radial-gradient(circle,transparent 5px,#000 5.5px);mask:radial-gradient(circle,transparent 5px,#000 5.5px);flex:none}
/* panes: opaque content layer */
.panes{flex:1;display:flex;min-height:0;border-top:.5px solid var(--sep)}
.pane{flex:1;min-width:0;display:flex;flex-direction:column;position:relative;background:var(--content)}
.pane+.pane{border-left:1px solid var(--sep2)}
.tabs{height:28px;flex:none;display:flex;gap:2px;padding:3px 6px;background:var(--chrome);border-bottom:.5px solid var(--sep)}
.tab{flex:1;max-width:200px;display:flex;align-items:center;justify-content:center;gap:5px;border-radius:6px;font-size:12px;color:var(--label2);padding:0 8px;white-space:nowrap;overflow:hidden}
.tab.on{background:var(--content);color:var(--label);box-shadow:0 0 0 .5px var(--sep2)}
.tab.add{flex:none;width:24px;padding:0}
.path{height:30px;flex:none;display:flex;align-items:center;gap:3px;padding:0 10px;background:var(--chrome);border-bottom:.5px solid var(--sep);font-size:12px;color:var(--label2);white-space:nowrap;overflow:hidden}
.path .cr{display:flex;align-items:center;gap:4px}
.pane.active .path .cr.last{color:var(--label);font-weight:600}
.ic .pane.active .path{box-shadow:inset 0 2px 0 var(--accent)}
.badge{display:inline-flex;align-items:center;gap:5px;height:18px;padding:0 7px;border-radius:9px;background:var(--fill);font-size:11px;font-weight:500;color:var(--label2)}
.banner{flex:none;display:flex;align-items:center;gap:8px;min-height:30px;padding:5px 10px;font-size:12px;border-bottom:.5px solid var(--sep);background:var(--alt)}
.banner.warn{background:color-mix(in srgb,var(--orange) 13%,var(--content))}
.banner.err{background:color-mix(in srgb,var(--red) 11%,var(--content))}
.banner .lnk,.lnk{color:var(--accent);font-weight:500}
.banner .r{margin-left:auto;display:flex;gap:12px;white-space:nowrap;flex:none;padding-left:8px}
.lh{height:24px;flex:none;display:grid;align-items:center;font-size:11px;font-weight:600;color:var(--label2);border-bottom:.5px solid var(--sep);padding:0 10px}
.lh>div+div{border-left:.5px solid var(--sep);padding-left:8px}
.rows{flex:1;overflow:hidden;position:relative}
.row{display:grid;align-items:center;height:24px;padding:0 6px;margin:0 4px;border-radius:6px;font-size:13px;white-space:nowrap}
.row:nth-child(even){background:var(--alt)}
.row>div{overflow:hidden;text-overflow:ellipsis;padding-left:4px}
.row .n{display:flex;align-items:center;gap:6px}
.row .n .st{margin-left:auto;display:flex;align-items:center;gap:4px;font-size:11px;color:var(--label2);padding-right:4px}
.row .s{font-size:12px;color:var(--label2);font-variant-numeric:tabular-nums}
.row.sel{background:var(--selin)}
.pane.active .row.sel{background:var(--sel);color:var(--selfg)}
.pane.active .row.sel .s,.pane.active .row.sel .st,.pane.active .row.sel svg{color:var(--selfg)}
.row.drop{box-shadow:inset 0 0 0 2px var(--accent);background:color-mix(in srgb,var(--accent) 14%,transparent)}
.row.focus{box-shadow:inset 0 0 0 2px color-mix(in srgb,var(--accent) 70%,transparent)}
.row.dim .n,.row.dim .s{opacity:.5}
.pane.dropall .rows{box-shadow:inset 0 0 0 2px var(--accent)}
.c3col{grid-template-columns:1fr 132px 74px}
.status{height:22px;flex:none;display:flex;align-items:center;justify-content:center;gap:6px;font-size:11px;color:var(--label2);border-top:.5px solid var(--sep);background:var(--chrome);white-space:nowrap}
.empty{flex:1;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:6px;text-align:center;padding:24px;color:var(--label2)}
.empty b{font-size:15px;font-weight:600;color:var(--label)}.empty p{max-width:300px;font-size:12px}
.empty .big{color:var(--label3);margin-bottom:6px}
.spin{width:18px;height:18px;border-radius:50%;background:conic-gradient(transparent,var(--label2));-webkit-mask:radial-gradient(circle,transparent 5.5px,#000 6px);mask:radial-gradient(circle,transparent 5.5px,#000 6px)}
.skel{height:10px;border-radius:5px;background:var(--fill)}
/* controls */
.btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;height:28px;padding:0 14px;border-radius:14px;background:var(--fill2);font-size:13px;font-weight:500;white-space:nowrap}
.btn.pri{background:var(--accent);color:#fff}.btn.destr{color:var(--red)}.btn.sm{height:22px;padding:0 10px;font-size:12px;border-radius:11px}
.btn.dis{opacity:.4}
.field{height:24px;border-radius:6px;background:var(--field);box-shadow:0 0 0 .5px var(--sep2);padding:0 7px;display:flex;align-items:center;gap:6px;font-size:13px;white-space:nowrap;overflow:hidden}
.field.foc{box-shadow:0 0 0 3px color-mix(in srgb,var(--accent) 45%,transparent),0 0 0 .5px var(--accent)}
.field.ph{color:var(--label3)}
.popup{height:24px;border-radius:6px;background:var(--fill);padding:0 6px 0 8px;display:inline-flex;align-items:center;gap:8px;font-size:13px;white-space:nowrap}
.popup svg{margin-left:auto}
.seg{display:inline-flex;height:26px;border-radius:13px;background:var(--fill);padding:2px;font-size:12px;font-weight:500}
.seg span{display:flex;align-items:center;gap:5px;padding:0 11px;border-radius:11px;color:var(--label2)}
.seg span.on{background:var(--content);color:var(--label);box-shadow:0 0 0 .5px var(--sep2),0 1px 2px rgba(0,0,0,.12)}
.chk{display:inline-flex;align-items:center;gap:6px;font-size:13px}
.chk i{width:14px;height:14px;border-radius:4px;box-shadow:0 0 0 .5px var(--sep2);background:var(--field);display:grid;place-items:center;color:#fff}
.chk.on i{background:var(--accent);box-shadow:none}
.sw{width:28px;height:16px;border-radius:8px;background:var(--fill2);position:relative;flex:none}.sw::after{content:"";position:absolute;left:1.5px;top:1.5px;width:13px;height:13px;border-radius:50%;background:#fff;box-shadow:0 1px 2px rgba(0,0,0,.3)}
.sw.on{background:var(--accent)}.sw.on::after{left:13.5px}
.form{display:grid;grid-template-columns:150px 1fr;gap:9px 10px;align-items:center}
.form>label{text-align:right;color:var(--label2);font-size:13px}
.form .full{grid-column:2}
.form>.seg,.form>.popup,.form>.field[style]{justify-self:start}
.hint{font-size:11px;color:var(--label2)}
.grp{background:var(--group);border-radius:10px;box-shadow:0 0 0 .5px var(--sep)}
.grp>div{display:flex;align-items:center;gap:10px;min-height:36px;padding:6px 12px}
.grp>div+div{border-top:.5px solid var(--sep)}
.grp .r{margin-left:auto;display:flex;align-items:center;gap:8px;color:var(--label2)}
.card{background:var(--group);border-radius:10px;box-shadow:0 0 0 .5px var(--sep)}
.gh{font-size:12px;font-weight:600;color:var(--label2);margin:16px 4px 6px}
.bar{height:5px;border-radius:3px;background:var(--fill2);overflow:hidden}.bar>i{display:block;height:100%;background:var(--accent);border-radius:3px}
.bar.ok>i{background:var(--green)}.bar.err>i{background:var(--red)}.bar.pau>i{background:var(--label3)}
/* sheets, alerts, popovers, palette: Liquid Glass (regular, thick) */
.scrim{position:absolute;inset:0;background:var(--scrim);z-index:5}
.sheet{position:absolute;left:50%;top:50%;transform:translate(-50%,-50%);z-index:6;border-radius:20px;background:var(--glassthick);border:.5px solid var(--gborder);box-shadow:0 0 0 .5px var(--gstroke),0 24px 60px rgba(0,0,0,.35);backdrop-filter:blur(40px) saturate(1.6);padding:20px;color:var(--label)}
.sheet h3{font-size:15px;font-weight:650;margin-bottom:4px}.sheet p{font-size:12px;color:var(--label2)}
.sheet .acts{display:flex;justify-content:flex-end;gap:8px;margin-top:18px}.sheet .acts .l{margin-right:auto;display:flex;gap:8px;align-items:center}
.alert{width:300px;text-align:center;padding:22px 18px 16px}.alert h3{font-size:13px;font-weight:700}.alert .acts{flex-direction:column;gap:6px}.alert .acts .btn{width:100%}
.pop{position:absolute;z-index:6;border-radius:16px;background:var(--glassthick);border:.5px solid var(--gborder);box-shadow:0 0 0 .5px var(--gstroke),0 16px 40px rgba(0,0,0,.3);padding:12px;color:var(--label);backdrop-filter:blur(40px) saturate(1.6);-webkit-backdrop-filter:blur(40px) saturate(1.6)}
.kbd{display:inline-flex;align-items:center;height:18px;padding:0 5px;border-radius:5px;background:var(--fill);font-size:11px;color:var(--label2);font-weight:500}
.bottom{flex:none;display:flex;flex-direction:column;border-top:1px solid var(--sep2);background:var(--content)}
.bh{height:34px;flex:none;display:flex;align-items:center;gap:10px;padding:0 10px;background:var(--chrome);border-bottom:.5px solid var(--sep)}
.tr{display:grid;grid-template-columns:22px 1.3fr 1.6fr 190px 86px 70px 60px;align-items:center;height:30px;padding:0 10px;font-size:12px;gap:8px;white-space:nowrap}
.tr:nth-child(even){background:var(--alt)}.tr>div{overflow:hidden;text-overflow:ellipsis}.tr .s{color:var(--label2);font-variant-numeric:tabular-nums}
.tr.h{height:24px;font-size:11px;font-weight:600;color:var(--label2);border-bottom:.5px solid var(--sep);background:none}
.tr.grp-row{font-weight:600;background:none}
.term{flex:1;background:var(--term);color:var(--termfg);font:12px/1.5 "SF Mono",ui-monospace,Menlo,monospace;padding:8px 12px;white-space:pre;overflow:hidden}
.term .p{color:var(--green)}.term .d{color:var(--accent)}.term .cur{display:inline-block;width:7px;height:14px;background:var(--termfg);vertical-align:-2px}
.cols{flex:1;display:flex;min-height:0}.col{width:190px;flex:none;border-right:.5px solid var(--sep);padding-top:4px;overflow:hidden}
.col .row{grid-template-columns:1fr 14px}
.col.prev{flex:1;width:auto;border:0;display:flex;flex-direction:column;align-items:center;padding:18px 14px;gap:8px;text-align:center}
.thumb{border-radius:8px;background:linear-gradient(135deg,#7fb2ff,#ffc7a8 60%,#ffe9b0);box-shadow:0 0 0 .5px var(--sep2),0 4px 14px rgba(0,0,0,.18)}
.icons{flex:1;display:grid;grid-template-columns:repeat(auto-fill,96px);gap:10px 6px;padding:14px;align-content:start;overflow:hidden}
.ig{display:flex;flex-direction:column;align-items:center;gap:4px;font-size:12px;text-align:center}
.ig .art{width:72px;height:64px;display:grid;place-items:center;border-radius:8px}
.ig span{padding:1px 6px;border-radius:5px;max-width:92px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.ig.sel .art{background:var(--fill2)}.ig.sel span{background:var(--selin)}
.pane.active .ig.sel span{background:var(--sel);color:#fff}
.kv{display:grid;grid-template-columns:86px 1fr;gap:5px 8px;font-size:12px}.kv>span:nth-child(odd){color:var(--label2);text-align:right}
.ih{font-size:11px;font-weight:600;color:var(--label2);margin:14px 0 6px;padding-top:10px;border-top:.5px solid var(--sep)}
.dialogwin{position:relative;border-radius:18px;overflow:hidden;background:var(--chrome);color:var(--label);box-shadow:0 0 0 .5px var(--winstroke),0 28px 70px rgba(0,0,0,.34)}
.dw-bar{height:52px;display:flex;align-items:center;gap:10px;padding:0 14px 0 84px;position:relative;border-bottom:.5px solid var(--sep)}
.dw-bar b{font-size:14px;font-weight:650}
.flexr{display:flex;align-items:center;gap:8px}.flexc{display:flex;flex-direction:column}
.chip{display:inline-flex;align-items:center;gap:5px;height:22px;padding:0 9px;border-radius:11px;background:var(--fill);font-size:12px;font-weight:500}
.menu{display:inline-block;vertical-align:top;border-radius:10px;background:var(--glassthick);border:.5px solid var(--gborder);box-shadow:0 0 0 .5px var(--gstroke),0 12px 30px rgba(0,0,0,.25);padding:5px;font-size:13px;min-width:210px;color:var(--label)}
.menu h4{font-size:11px;font-weight:600;color:var(--label2);padding:4px 9px}
.menu div{display:flex;justify-content:space-between;gap:22px;height:22px;align-items:center;padding:0 9px;border-radius:5px;white-space:nowrap}
.menu div span{color:var(--label2)}.menu hr{border:0;border-top:.5px solid var(--sep);margin:4px 9px}
.menu div.on{background:var(--accent);color:#fff}.menu div.on span{color:#fff}
"""

P = {
 'folder': '<path class="f" d="M1.5 4.2c0-.95.75-1.7 1.7-1.7h2.9c.4 0 .8.17 1.07.47L8.3 4.1h4.5c.95 0 1.7.75 1.7 1.7v6c0 .95-.75 1.7-1.7 1.7H3.2c-.95 0-1.7-.75-1.7-1.7z"/>',
 'doc': '<path d="M4 1.5h5l3.5 3.5v8.5a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-11a1 1 0 0 1 1-1z"/><path d="M9 1.5V5h3.5"/>',
 'image': '<rect x="2" y="3" width="12" height="10" rx="1.6"/><path d="M2.5 11.2 6 7.8l2.4 2.4 2-2 3 3"/><circle class="f" cx="10.6" cy="5.8" r="1"/>',
 'zip': '<path d="M4 1.5h5l3.5 3.5v8.5a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-11a1 1 0 0 1 1-1z"/><path d="M7.5 2v1M7.5 4.5v1M7.5 7v1M7.5 9.5v2" />',
 'code': '<path d="M5.5 4.5 2 8l3.5 3.5M10.5 4.5 14 8l-3.5 3.5"/>',
 'server': '<rect x="2" y="3" width="12" height="4.3" rx="1.2"/><rect x="2" y="8.7" width="12" height="4.3" rx="1.2"/><circle class="f" cx="4.4" cy="5.15" r=".7"/><circle class="f" cx="4.4" cy="10.85" r=".7"/>',
 'globe': '<circle cx="8" cy="8" r="6"/><path d="M2 8h12M8 2c-2.4 2-2.4 10 0 12M8 2c2.4 2 2.4 10 0 12"/>',
 'cloud': '<path d="M4.6 12.5a3 3 0 0 1-.5-5.95 4 4 0 0 1 7.7-.55 3.25 3.25 0 0 1-.3 6.5z"/>',
 'house': '<path d="M2 7.6 8 2.6l6 5M3.6 6.6v6.4h8.8V6.6"/>',
 'desktop': '<rect x="1.5" y="2.5" width="13" height="8.5" rx="1.5"/><path d="M6 13.5h4M8 11v2.5"/>',
 'download': '<circle cx="8" cy="8" r="6.2"/><path d="M8 4.6v6M5.5 8.2 8 10.7l2.5-2.5"/>',
 'clock': '<circle cx="8" cy="8" r="6.2"/><path d="M8 4.5V8l2.4 1.5"/>',
 'chev-r': '<path d="M6 3.5 10.5 8 6 12.5"/>', 'chev-l': '<path d="M10 3.5 5.5 8l4.5 4.5"/>', 'chev-d': '<path d="M3.5 6 8 10.5 12.5 6"/>',
 'updown': '<path d="M5 6.5 8 3.5l3 3M5 9.5l3 3 3-3"/>',
 'sidebar': '<rect x="1.5" y="2.5" width="13" height="11" rx="2.6"/><path d="M6 2.5v11"/>',
 'sidebar-r': '<rect x="1.5" y="2.5" width="13" height="11" rx="2.6"/><path d="M10 2.5v11"/>',
 'search': '<circle cx="7" cy="7" r="4.3"/><path d="m10.2 10.2 3.4 3.4"/>',
 'plus': '<path d="M8 3v10M3 8h10"/>', 'xmark': '<path d="m4 4 8 8M12 4l-8 8"/>', 'check': '<path d="m3 8.5 3.2 3L13 4.5"/>',
 'transfers': '<path d="M5 13V3.5M2.5 6 5 3.5 7.5 6M11 3v9.5M8.5 10l2.5 2.5 2.5-2.5"/>',
 'up': '<path d="M8 13V3.5M4.5 7 8 3.5 11.5 7"/>', 'down': '<path d="M8 3v9.5M4.5 9 8 12.5 11.5 9"/>',
 'terminal': '<rect x="1.5" y="2.5" width="13" height="11" rx="2"/><path d="m4.5 6 2.5 2-2.5 2M8.5 10.5h3"/>',
 'sync': '<path d="M13 6.5A5.2 5.2 0 0 0 3.6 5M3 2.4v2.9h2.9M3 9.5a5.2 5.2 0 0 0 9.4 1.5M13 13.6v-2.9h-2.9"/>',
 'info': '<circle cx="8" cy="8" r="6.2"/><path d="M8 7.3v3.9"/><circle class="f" cx="8" cy="5" r=".8"/>',
 'lock': '<rect x="3.5" y="7" width="9" height="6.5" rx="1.5"/><path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2"/>',
 'warn': '<path d="M8 2.2 14.3 13.3H1.7z"/><path d="M8 6.5V10"/><circle class="f" cx="8" cy="11.6" r=".7"/>',
 'pause': '<path d="M5.5 3.5v9M10.5 3.5v9"/>', 'play': '<path class="f" d="M5 3l8 5-8 5z"/>',
 'pencil': '<path d="m10.5 2.5 3 3L6 13H3v-3z"/>',
 'gear': '<circle cx="8" cy="8" r="2.2"/><path d="M8 1.8v2M8 12.2v2M1.8 8h2M12.2 8h2M3.6 3.6 5 5M11 11l1.4 1.4M3.6 12.4 5 11M11 5l1.4-1.4"/>',
 'list': '<path d="M2.5 4h11M2.5 8h11M2.5 12h11"/>',
 'columns': '<rect x="1.5" y="2.5" width="13" height="11" rx="2"/><path d="M5.8 2.5v11M10.2 2.5v11"/>',
 'grid': '<rect x="2" y="2" width="5" height="5" rx="1.2"/><rect x="9" y="2" width="5" height="5" rx="1.2"/><rect x="2" y="9" width="5" height="5" rx="1.2"/><rect x="9" y="9" width="5" height="5" rx="1.2"/>',
 'key': '<circle cx="5" cy="11" r="2.6"/><path d="m7 9 6-6M11 5l2 2M9.3 6.7l1.5 1.5"/>',
 'trash': '<path d="M3 4.5h10M6 4.5V3h4v1.5M4.5 4.5l.6 9h5.8l.6-9"/>',
 'offline': '<path d="M2 2l12 12M3 7.4a7.3 7.3 0 0 1 2-1.3M13 7.4a7.3 7.3 0 0 0-4.2-2M5.6 10a3.5 3.5 0 0 1 4.8 0"/><circle class="f" cx="8" cy="12.4" r=".8"/>',
 'ellipsis': '<circle class="f" cx="3.5" cy="8" r="1.2"/><circle class="f" cx="8" cy="8" r="1.2"/><circle class="f" cx="12.5" cy="8" r="1.2"/>',
 'arrow-r': '<path d="M2.5 8h11M9.5 4l4 4-4 4"/>', 'arrow-l': '<path d="M13.5 8h-11M6.5 4l-4 4 4 4"/>',
 'eye': '<path d="M1.5 8S4 3.5 8 3.5 14.5 8 14.5 8 12 12.5 8 12.5 1.5 8 1.5 8z"/><circle cx="8" cy="8" r="2"/>',
 'drive': '<rect x="2" y="9" width="12" height="4.5" rx="1.3"/><path d="M2.8 9 4.5 3.5h7L13.2 9"/><circle class="f" cx="11.5" cy="11.25" r=".7"/>',
 'reload': '<path d="M13 8a5 5 0 1 1-1.5-3.6M13 2.4v3.1H9.9"/>',
 'star': '<path d="m8 2 1.8 3.8 4.2.5-3.1 2.9.8 4.1L8 11.3l-3.7 2 .8-4.1L2 6.3l4.2-.5z"/>',
 'equal': '<path d="M3.5 6h9M3.5 10h9"/>',
 'stop': '<circle cx="8" cy="8" r="6.2"/><path d="m5.6 5.6 4.8 4.8M10.4 5.6l-4.8 4.8"/>',
 'cmd': '<path d="M6 6h4v4H6zM6 6V4.5A1.5 1.5 0 1 0 4.5 6H6M10 6V4.5A1.5 1.5 0 1 1 11.5 6H10M6 10v1.5A1.5 1.5 0 1 1 4.5 10H6M10 10v1.5a1.5 1.5 0 1 0 1.5-1.5H10"/>',
 'tag': '<circle class="f" cx="8" cy="8" r="4"/>',
 'share': '<path d="M8 10V2.5M5.5 5 8 2.5 10.5 5M4 8v4.5a1 1 0 0 0 1 1h6a1 1 0 0 0 1-1V8"/>',
}
KIND_CLS = {'folder': 'c-folder'}


def ico(name, size=16, cls=''):
    c = cls or KIND_CLS.get(name, '')
    return f'<svg class="i {c}" width="{size}" height="{size}" viewBox="0 0 16 16">{P[name]}</svg>'


def btn(label, cls=''):
    return f'<span class="btn {cls}">{label}</span>'


def chk(label, on=False):
    return f'<span class="chk {"on" if on else ""}"><i>{ico("check", 10) if on else ""}</i>{label}</span>'


def popup(label, w=None):
    st = f' style="width:{w}px"' if w else ''
    return f'<span class="popup"{st}>{label}{ico("updown", 12, "c2")}</span>'


def field(text='', cls='', w=None, mono=False):
    st = f' style="width:{w}px"' if w else ''
    return f'<div class="field {cls} {"mono" if mono else ""}"{st}>{text}</div>'


def seg(items, on=0):
    return '<span class="seg">' + ''.join(f'<span class="{"on" if i == on else ""}">{t}</span>' for i, t in enumerate(items)) + '</span>'


def sidebar(sel='Documents', servers=None):
    servers = servers or [('web01.example.com', 'server', 'ok'), ('staging', 'server', 'off'), ('media-archive', 'cloud', 'off'), ('files.example.org', 'globe', 'off'), ('legacy-ftp', 'server', 'off')]
    def it(icon, label, right=''):
        return f'<div class="sb-i {"on" if label == sel else ""}">{ico(icon, 16, "c-acc")}{label}<span class="r">{right}</span></div>'
    h = '<div class="lights"><i></i><i></i><i></i></div>'
    h += '<div class="sb-h">Favourites</div>' + it('house', 'crc') + it('desktop', 'Desktop') + it('doc', 'Documents') + it('download', 'Downloads') + it('folder', 'Projects')
    h += '<div class="sb-h">Locations</div>' + it('drive', 'Macintosh HD') + it('drive', 'Backup SSD')
    h += '<div class="sb-h">Servers</div>' + ''.join(it(i, n, f'<i class="dot {s}"></i>') for n, i, s in servers)
    h += '<div class="sb-h">Tags</div>' + f'<div class="sb-i">{ico("tag", 12, "c-red")}Urgent</div><div class="sb-i">{ico("tag", 12, "c-green")}Client</div>'
    return f'<div class="sidebar">{h}</div>'


def toolbar(title, subtitle, view=1, transfers=None, panel_on=None, insp=False):
    views = ''.join(f'<span class="tb {"on" if i == view else ""}">{ico(n)}</span>' for i, n in enumerate(['grid', 'list', 'columns']))
    search = f'<div class="g"><span class="tb">{ico("search")}</span></div>' if insp else f'<div class="g search">{ico("search", 14)}Search</div>'
    tr = f'<span class="tb">{ico("transfers")}</span>' if transfers is None else f'<span class="tb" style="gap:6px"><i class="ring" style="--p:{transfers}%"></i><span class="num">3</span></span>'
    return f'''<div class="toolbar">
<div class="g"><span class="tb">{ico("chev-l")}</span><span class="tb c3">{ico("chev-r")}</span></div>
<div class="ttl"><b>{title}</b><span>{subtitle}</span></div><div class="sp"></div>
<div class="g">{views}</div>
<div class="g"><span class="tb">{ico("plus")}</span><span class="tb">{ico("sync")}</span><span class="tb">{ico("share")}</span><span class="tb">{ico("ellipsis")}</span></div>
<div class="g"><span class="tb">{ico("server")}{'' if insp else '<span>Connect</span>'}</span></div>
<div class="g"><span class="tb {"on" if panel_on == "transfers" else ""}">{tr}</span><span class="tb {"on" if panel_on == "terminal" else ""}">{ico("terminal")}</span></div>
{search}
<div class="g"><span class="tb {"on" if insp else ""}">{ico("sidebar-r")}</span></div></div>'''


def crumbs(items):
    out = []
    for i, (icn, label) in enumerate(items):
        last = i == len(items) - 1
        out.append(f'<span class="cr {"last" if last else ""}">{ico(icn, 14) if icn else ""}{label}</span>')
    return ico('chev-r', 10, 'c3').join(out)


def pane(content, path, *, active=False, tabs=None, status='', badge='', banner='', cls=''):
    t = ''
    if tabs:
        t = '<div class="tabs">' + ''.join(f'<div class="tab {"on" if on else ""}">{ico(i, 13) if i else ""}{n}</div>' for n, i, on in tabs) + f'<div class="tab add">{ico("plus", 12)}</div></div>'
    p = f'<div class="path">{crumbs(path)}<span class="sp"></span>{badge}</div>'
    s = f'<div class="status">{status}</div>' if status else ''
    return f'<div class="pane {"active" if active else ""} {cls}">{t}{p}{banner}{content}{s}</div>'


def badge(proto, state='ok', text=None):
    return f'<span class="badge"><i class="dot {state}"></i>{text or proto}</span>'


def listview(rows, sel=(), drop=None, focus=None, dim=(), h=24):
    hd = '<div class="lh c3col"><div>Name</div><div>Date Modified</div><div>Size</div></div>'
    out = []
    for i, r in enumerate(rows):
        name, kind, date, size = r[:4]
        st = r[4] if len(r) > 4 else ''
        cl = ' '.join(c for c, on in (('sel', i in sel), ('drop', i == drop), ('focus', i == focus), ('dim', i in dim)) if on)
        stt = f'<span class="st">{st}</span>' if st else ''
        out.append(f'<div class="row c3col {cl}" style="height:{h}px"><div class="n">{ico(kind, 16 if h < 28 else 18, "" if kind == "folder" else "c2")}{name}{stt}</div><div class="s">{date}</div><div class="s">{size}</div></div>')
    return hd + '<div class="rows" style="padding-top:2px">' + ''.join(out) + '</div>'


def mainwin(left, right, *, title, subtitle, sel='Documents', view=1, transfers=None, panel_on=None, inspector='', bottom='', overlay='', h=780, servers=None, single=False):
    insp = f'<div class="inspector">{inspector}</div>' if inspector else ''
    panes = f'<div class="panes">{left}{"" if single else right}</div>'
    return f'''<div class="win" style="height:{h}px">{sidebar(sel, servers)}<div class="main {"insp" if inspector else ""}">
{toolbar(title, subtitle, view, transfers, panel_on, bool(inspector))}{panes}{bottom}</div>{insp}{overlay}</div>'''


def sheet(inner, w=460, cls='', top=None):
    st = f'width:{w}px;' + (f'top:{top}px;transform:translateX(-50%);' if top else '')
    return f'<div class="scrim"></div><div class="sheet {cls}" style="{st}">{inner}</div>'


def page(fname, title, notes, body, variants=('light', 'dark'), outdir='.'):
    import os
    labels = {'light': 'Light', 'dark': 'Dark', 'light ic': 'Light · Increase Contrast + Reduce Transparency', 'dark ic': 'Dark · Increase Contrast + Reduce Transparency'}
    stages = ''.join(f'<div class="stage {v}"><span class="tag">{labels[v]}</span>{body}</div>' for v in variants)
    nl = ''.join(f'<li>{n}</li>' for n in notes)
    html = f'''<!doctype html><html lang="en"><head><meta charset="utf-8"><title>{title} · Cleaner File Manager mockup</title>
<meta name="viewport" content="width=device-width,initial-scale=1"><style>{CSS}</style></head>
<body><div class="page"><h1>{title}</h1><p class="note">Static design mockup for Cleaner File Manager (macOS 27). Icons are stand-ins for the SF Symbols named in design-spec.md. Generated by _src/build.py.</p><ul class="note">{nl}</ul>{stages}</div></body></html>'''
    with open(os.path.join(outdir, fname), 'w') as f:
        f.write(html)
    return fname
