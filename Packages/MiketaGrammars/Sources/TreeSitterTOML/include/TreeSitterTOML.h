// scripts/update-grammars.sh が作る。直接編集しない。
#ifndef TREE_SITTER_TOML_H_
#define TREE_SITTER_TOML_H_

typedef struct TSLanguage TSLanguage;

const TSLanguage *tree_sitter_toml(void);

#endif // TREE_SITTER_TOML_H_
