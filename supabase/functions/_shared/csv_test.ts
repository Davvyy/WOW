import { assertEquals } from '@std/assert';
import { toCsv } from './csv.ts';

Deno.test('CSV: BOM·따옴표·쉼표 이스케이프', () => {
  assertEquals(toCsv([{ nickname: '지수', note: 'a,"b"', s_d: 28.8 }]), '﻿nickname,note,s_d\r\n지수,"a,""b""",28.8\r\n');
  assertEquals(toCsv([]), '﻿');
});

Deno.test('CSV: 수식으로 시작하는 문자열 칸은 앞에 따옴표(숫자 칸은 그대로)', () => {
  assertEquals(toCsv([{ nickname: '=HYPERLINK("x")', note: '+1', who: '@me', d_d: -350.5, minus: '-3', tab: '\tx' }]),
    '﻿nickname,note,who,d_d,minus,tab\r\n"\'=HYPERLINK(""x"")",\'+1,\'@me,-350.5,\'-3,\'\tx\r\n');
});
