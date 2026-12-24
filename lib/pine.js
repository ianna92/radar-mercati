(function (global) {
  'use strict';

  function numOk(v) {
    return typeof v === 'number' && Number.isFinite(v);
  }

  function safeStr(s) {
    return String(s || '').replace(/["\\\r\n]/g, ' ').trim();
  }

  const LIGHT_PINE_COLORS = new Set([
    'color.yellow',
    'color.aqua',
    'color.silver',
    'color.lime'
  ]);

  function pineTextColor(col) {
    return LIGHT_PINE_COLORS.has(col) ? 'color.black' : 'color.white';
  }

  function mergeNearbyLevels(levels, tolerance = 0.5) {
    const valid = levels
      .filter((lv) => Number.isFinite(lv.price))
      .sort((a, b) => b.price - a.price);

    const merged = [];
    for (const lv of valid) {
      const prev = merged[merged.length - 1];
      if (prev && Math.abs(prev.price - lv.price) <= tolerance) {
        if (!prev.labels.includes(lv.label)) {
          prev.labels.push(lv.label);
        }
      } else {
        merged.push({
          price: lv.price,
          labels: [lv.label],
          col: lv.col,
          style: lv.style
        });
      }
    }
    return merged.map((m) => ({
      price: m.price,
      label: m.labels.join(' / '),
      col: m.col,
      tcol: pineTextColor(m.col),
      style: m.style
    }));
  }

  function generatePineScript(sym, box) {
    if (!box) return '';
    const shortSym = safeStr((sym || box.sym || 'NQ').replace('=F', ''));
    const session = safeStr(box.ny_session || 'odierna');
    const lines = [];
    lines.push('//@version=5');
    lines.push(`indicator("Radar Mercati · ${shortSym} (${session})", overlay=true, max_lines_count=60, max_boxes_count=25, max_labels_count=60)`);
    lines.push('');
    lines.push('var line[]  a_lines  = array.new_line()');
    lines.push('var label[] a_labels = array.new_label()');
    lines.push('var box[]   a_boxes  = array.new_box()');
    lines.push('');
    lines.push('if barstate.islast');
    lines.push('    for ln in a_lines');
    lines.push('        line.delete(ln)');
    lines.push('    array.clear(a_lines)');
    lines.push('    for lb in a_labels');
    lines.push('        label.delete(lb)');
    lines.push('    array.clear(a_labels)');
    lines.push('    for bx in a_boxes');
    lines.push('        box.delete(bx)');
    lines.push('    array.clear(a_boxes)');
    lines.push('');
    lines.push('f_valid_scale(_price) =>');
    lines.push('    not na(_price) and not na(close) and close > 0 and math.abs(close - _price) / close < 0.25');
    lines.push('');
    lines.push('f_hline(_price, _label, _col, _tcol, _style) =>');
    lines.push('    if barstate.islast and f_valid_scale(_price)');
    lines.push('        x1 = math.max(0, bar_index - 60)');
    lines.push('        array.push(a_lines, line.new(x1, _price, bar_index + 12, _price, extend=extend.right, color=_col, style=_style, width=1))');
    lines.push('        array.push(a_labels, label.new(bar_index + 12, _price, _label + " (" + str.tostring(_price, format.mintick) + ")", style=label.style_label_left, color=color.new(_col, 20), textcolor=_tcol, size=size.small))');
    lines.push('');
    lines.push('f_vbox(_top, _bot, _label, _col) =>');
    lines.push('    if barstate.islast and f_valid_scale(_top) and f_valid_scale(_bot)');
    lines.push('        x1 = math.max(0, bar_index - 50)');
    lines.push('        array.push(a_boxes, box.new(x1, _top, bar_index + 10, _bot, extend=extend.right, border_color=color.new(_col, 35), bgcolor=color.new(_col, 86), text=_label, text_color=_col, text_size=size.tiny, text_halign=text.align_right))');
    lines.push('');

    const styleMap = {
      asia: ['color.aqua', 'line.style_dashed'],
      londra: ['color.fuchsia', 'line.style_dashed'],
      overnight: ['color.purple', 'line.style_dotted'],
      ieri: ['color.gray', 'line.style_solid'],
      ieri_c: ['color.silver', 'line.style_dotted'],
      ny_open: ['color.blue', 'line.style_solid'],
      ny: ['color.new(color.blue, 30)', 'line.style_dotted']
    };

    const rawLevels = [];
    const rows = Array.isArray(box.rows) ? box.rows : [];
    for (const r of rows) {
      if (r.qui || !numOk(r.val)) continue;
      const spec = styleMap[r.tag] || ['color.gray', 'line.style_dashed'];
      rawLevels.push({
        price: r.val,
        label: safeStr(r.label),
        col: spec[0],
        style: spec[1]
      });
    }

    if (box.adr) {
      const roundTick = (v) => Math.round(v * 4) / 4;
      const upVal = numOk(box.adr.intraday_upper) ? box.adr.intraday_upper : box.adr.upper;
      const dnVal = numOk(box.adr.intraday_lower) ? box.adr.intraday_lower : box.adr.lower;
      if (numOk(upVal)) {
        rawLevels.push({ price: roundTick(upVal), label: 'ADR(14) +100% Intraday', col: 'color.orange', style: 'line.style_dotted' });
      }
      if (numOk(dnVal)) {
        rawLevels.push({ price: roundTick(dnVal), label: 'ADR(14) -100% Intraday', col: 'color.orange', style: 'line.style_dotted' });
      }
    }

    const brinks = Array.isArray(box.brinks) ? box.brinks : [];
    for (const br of brinks) {
      const lbl = safeStr(br.et_label || br.label || 'Brinks');
      if (numOk(br.h)) {
        rawLevels.push({ price: br.h, label: `${lbl} H`, col: 'color.yellow', style: 'line.style_dashed' });
      }
      if (numOk(br.l)) {
        rawLevels.push({ price: br.l, label: `${lbl} L`, col: 'color.yellow', style: 'line.style_dashed' });
      }
    }

    const mergedLevels = mergeNearbyLevels(rawLevels, 0.5).slice(0, 34);
    for (const lv of mergedLevels) {
      lines.push(`f_hline(${lv.price.toFixed(2)}, "${safeStr(lv.label)}", ${lv.col}, ${lv.tcol}, ${lv.style})`);
    }

    const vecs = Array.isArray(box.vettoriali)
      ? box.vettoriali.filter((v) => !(typeof v.mitigated_pct === 'number' && v.mitigated_pct >= 75)).slice(0, 8)
      : [];
    if (vecs.length) {
      lines.push('');
      lines.push('// Zone Vettoriali PVSRA 200% residue (mitigazione < 75%)');
      for (const v of vecs) {
        const top = numOk(v.rem_h) ? v.rem_h : v.h;
        const bot = numOk(v.rem_l) ? v.rem_l : v.l;
        if (!numOk(top) || !numOk(bot) || top <= bot) continue;
        const col = v.dir === 'up' ? 'color.lime' : 'color.red';
        const mitSuffix = (typeof v.mitigated_pct === 'number' && v.mitigated_pct > 0) ? ` (${v.mitigated_pct}% mit.)` : '';
        const tag = safeStr(`V200 ${v.dir === 'up' ? 'UP' : 'DN'} ${v.timestamp_et || v.when || ''}${mitSuffix}`);
        lines.push(`f_vbox(${top.toFixed(2)}, ${bot.toFixed(2)}, "${tag}", ${col})`);
      }
    }

    return lines.join('\n');
  }

  function generateTextSummary(sym, box) {
    if (!box) return '';
    const out = [];
    out.push(`${box.title || sym} · Prezzo: ${box.last} (Sessione NY ${box.ny_session || ''})`);
    if (box.adr) {
      out.push(`ADR(14): ${box.adr.adr14} pt | Oggi: ${box.adr.today} pt (${box.adr.pct}%)`);
    }
    out.push('');
    out.push('Livelli:');
    for (const r of (box.rows || [])) {
      if (r.qui) out.push(`▶ Prezzo attuale: ${r.val}`);
      else if (numOk(r.val)) out.push(`- ${r.label}: ${r.val}`);
    }
    if (box.brinks && box.brinks.length) {
      out.push('');
      out.push('Brinks:');
      for (const br of box.brinks) {
        const leg = br.second_leg ? ` · Possibile 2a gamba (${br.second_leg_dist_pts} pt / ${br.second_leg_adr_pct}% ADR14)` : '';
        out.push(`- ${br.label} (${br.et_label || ''}): ${br.l}–${br.h} · ${br.pattern} · ${br.status}${leg}`);
      }
    }
    if (box.vettoriali && box.vettoriali.length) {
      out.push('');
      out.push('Vettoriali 200% aperte:');
      for (const v of box.vettoriali) {
        out.push(`- ${v.dir === 'up' ? '▲' : '▼'} ${v.l}–${v.h} (${v.timestamp_et || v.when || ''}, vol x${v.volume_ratio || '2+'})`);
      }
    }
    return out.join('\n');
  }

  global.RadarPine = { generatePineScript, generateTextSummary, mergeNearbyLevels, pineTextColor };
})(typeof window !== 'undefined' ? window : globalThis);
