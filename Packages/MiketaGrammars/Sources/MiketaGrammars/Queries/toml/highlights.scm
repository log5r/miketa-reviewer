; scripts/update-grammars.sh が作る。直接編集しない。
; 元のクエリ: nvim-treesitter d3b72927d068ca6d30a7e2abf2eea660a14414a9 の runtime/queries/toml/highlights.scm
; （Apache-2.0）。scripts/convert-nvim-query.swift で、評価しない述語と指示を直し、優先度の順に並べ直した。

; ---- toml/highlights.scm
(bare_key) @property

[
  (string)
  (quoted_key)
] @string

(boolean) @boolean

(comment) @comment

(escape_sequence) @string.escape

(integer) @number

(float) @number.float

[
  (local_date)
  (local_date_time)
  (local_time)
  (offset_date_time)
] @string.special

"=" @operator

[
  "."
  ","
] @punctuation.delimiter

[
  "["
  "]"
  "[["
  "]]"
  "{"
  "}"
] @punctuation.bracket
