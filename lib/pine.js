(function (global) {
  'use strict';

  function numOk(v) {
    return typeof v === 'number' && Number.isFinite(v);
  }

  function safeStr(s) {
    return String(s || '').replace(/["\\\r\n]/g, ' ').trim();
  }

  function generatePineScript(sym, box) {
    if (!box) return '';
    const shortSym = safeStr((sym || box.sym || 'NQ').replace('=F', ''));
    const session = safeStr(box.ny_session || 'odierna');
    const lines = [];
    lines.push('//@version=5');
    lines.push(`indicator("Radar Mercati · ${shortSym} (${session})", overlay=true, max_lines_count=45, max_boxes_count=20, max_labels_count=45)`);
    lines.push('');
    lines.push('f_hline(_price, _label, _col, _style) =>');
    lines.push('    if barstate.islast and not na(_price)');
    lines.push('        line.new(bar_index - 60, _price, bar_index + 12, _price, extend=extend.right, color=_col, style=_style, width=1)');
    lines.push('        label.new(bar_index + 12, _price, _label + " (" + str.tostring(_price, format.mintick) + ")", style=label.style_label_left, color=color.new(_col, 75), textcolor=color.white, size=size.small)');
    lines.push('');
    lines.push('f_vbox(_top, _bot, _label, _col) =>');
    lines.push('    if barstate.islast and not na(_top) and not na(_bot)');
    lines.push('        box.new(bar_index - 50, _top, bar_index + 10, _bot, border_color=color.new(_col, 35), bgcolor=color.new(_col, 86), text=_label, text_color=color.white, text_size=size.tiny, text_halign=text.align_right)');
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

    const rows = Array.isArray(box.rows) ? box.rows : [];
    let lineCount = 0;
    for (const r of rows) {
      if (r.qui || !numOk(r.val) || lineCount >= 22) continue;
      const spec = styleMap[r.tag] || ['color.gray', 'line.style_dashed'];
      lines.push(`f_hline(${r.val.toFixed(2)}, "${safeStr(r.label)}", ${spec[0]}, ${spec[1]})`);
      lineCount++;
    }

    if (box.adr) {
      if (numOk(box.adr.upper) && lineCount < 26) {
        lines.push(`f_hline(${box.adr.upper.toFixed(2)}, "ADR(14) +100%", color.orange, line.style_dotted)`);
        lineCount++;
      }
      if (numOk(box.adr.lower) && lineCount < 27) {
        lines.push(`f_hline(${box.adr.lower.toFixed(2)}, "ADR(14) -100%", color.orange, line.style_dotted)`);
        lineCount++;
      }
    }

    const brinks = Array.isArray(box.brinks) ? box.brinks : [];
    for (const br of brinks) {
      if (lineCount >= 32) break;
      const lbl = safeStr(br.et_label || br.label || 'Brinks');
      if (numOk(br.h)) {
        lines.push(`f_hline(${br.h.toFixed(2)}, "${lbl} H", color.yellow, line.style_dashed)`);
        lineCount++;
      }
      if (numOk(br.l) && lineCount < 34) {
        lines.push(`f_hline(${br.l.toFixed(2)}, "${lbl} L", color.yellow, line.style_dashed)`);
        lineCount++;
      }
    }

    const vecs = Array.isArray(box.vettoriali) ? box.vettoriali.slice(0, 8) : [];
    if (vecs.length) {
      lines.push('');
      lines.push('// Zone Vettoriali PVSRA 200% non recuperate');
      for (const v of vecs) {
        if (!numOk(v.h) || !numOk(v.l)) continue;
        const col = v.dir === 'up' ? 'color.lime' : 'color.red';
        const tag = safeStr(`V200 ${v.dir === 'up' ? 'UP' : 'DN'} ${v.timestamp_et || v.when || ''}`);
        lines.push(`f_vbox(${v.h.toFixed(2)}, ${v.l.toFixed(2)}, "${tag}", ${col})`);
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

  global.RadarPine = { generatePineScript, generateTextSummary };
})(typeof window !== 'undefined' ? window : globalThis);
