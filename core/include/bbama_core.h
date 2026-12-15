#ifndef BBAMA_CORE_H
#define BBAMA_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BbamaCore BbamaCore;

// Lifecycle
BbamaCore* bbama_open(const char* db_path);
void       bbama_close(BbamaCore* core);
void       bbama_free_string(char* ptr);

// Positive whole amount with Korean units, or -1 if the input is invalid.
int64_t bbama_parse_amount(const char* amount);

// Scanning & Indexing
char* bbama_scan_diff(BbamaCore* core, const char* root_path, const char* config_json);
char* bbama_index_native_file(BbamaCore* core, const char* file_path, const char* home_path);
char* bbama_upsert_parsed_doc(BbamaCore* core, const char* parsed_doc_json);
char* bbama_mark_parse_failed(BbamaCore* core, const char* fail_json);
char* bbama_delete_document(BbamaCore* core, const char* file_path);

// Memory Cards & Graph
// excluded_dirs_json: JSON array of folders never sent to AI (NULL = none)
char* bbama_get_pending_card_batch(BbamaCore* core, int32_t limit, const char* excluded_dirs_json);
char* bbama_save_memory_cards(BbamaCore* core, const char* cards_json);

// Search, Cache & Stats
char* bbama_instant_search(BbamaCore* core, const char* req_json);
char* bbama_lookup_ai_cache(BbamaCore* core, const char* query, const char* provider, const char* model);
char* bbama_store_ai_cache(BbamaCore* core, const char* entry_json);
char* bbama_clear_ai_cache(BbamaCore* core);
char* bbama_collect_ai_candidates(BbamaCore* core, const char* query, int32_t max_candidates, const char* excluded_dirs_json);
char* bbama_get_documents_by_ids(BbamaCore* core, const char* ids_json);
char* bbama_record_open(BbamaCore* core, int64_t doc_id);
// Stored extracted text of one document (max_chars <= 0 means the core's default cap)
char* bbama_get_document_text(BbamaCore* core, int64_t doc_id, int32_t max_chars);
char* bbama_get_stats(BbamaCore* core);
char* bbama_get_failed_documents(BbamaCore* core, int32_t limit);
char* bbama_maintain_index(BbamaCore* core, int32_t force);
char* bbama_reset_index(BbamaCore* core);

#ifdef __cplusplus
}
#endif

#endif // BBAMA_CORE_H
