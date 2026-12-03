// CSV 직렬화(RFC 4180, UTF-8 BOM — 엑셀 한글 깨짐 방지)
export function toCsv(rows: Record<string, unknown>[]): string {
  if (rows.length === 0) return '﻿';
  const cols = Object.keys(rows[0]);
  const esc = (v: unknown) => {
    let s = v === null || v === undefined ? '' : String(v);
    // 수식 주입 방지(리뷰 L-10): 문자열 칸이 = + - @ 탭·CR 로 시작하면 엑셀이 수식으로 실행하므로 앞에 ' 를 붙인다.
    // 숫자 칸(음수 D_d 등)은 그대로 둔다.
    if (typeof v === 'string' && /^[=+\-@\t\r]/.test(s)) s = `'${s}`;
    return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  return '﻿' + [cols.join(','), ...rows.map((r) => cols.map((c) => esc(r[c])).join(','))].join('\r\n') + '\r\n';
}
