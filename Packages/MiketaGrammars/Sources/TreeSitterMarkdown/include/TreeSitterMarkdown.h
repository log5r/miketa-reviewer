// scripts/update-grammars.sh が作る。直接編集しない。
#ifndef TREE_SITTER_MARKDOWN_H_
#define TREE_SITTER_MARKDOWN_H_

typedef struct TSLanguage TSLanguage;

const TSLanguage *tree_sitter_markdown(void);

#endif // TREE_SITTER_MARKDOWN_H_
