// C interface exported by UDiffBridge.dll (Sources/udiff/Windows/BridgeAPI.swift).
//
// Everything here must be called on the GUI thread. Returned buffers belong to the caller and are
// released with udiff_free. Text offsets are UTF-16 units into tab-expanded line text.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    void *context;
    void (*state_changed)(void *context);  // Some snapshot below is out of date.
    void (*activate)(void *context);       // A request arrived: bring the window forward.
    void (*close_window)(void *context);   // The last review was submitted.
    // pixels: premultiplied RGBA valid only during the call; null when the image can't be decoded.
    void (*image_ready)(void *context, int32_t request, int32_t width, int32_t height,
                        int64_t changed, int64_t total, const uint8_t *pixels);
} udiff_callbacks;

// Lifecycle. udiff_start returns 0 if another instance already owns the IPC pipe.
int32_t udiff_start(const udiff_callbacks *callbacks);
void udiff_shutdown(void);
int32_t udiff_forward_open(const char *path, int32_t is_directory);  // Asks the running instance instead; 1 on success.
void *udiff_main_queue_handle(void);  // Win32 event signalled when Swift has main-thread work...
void udiff_drain_main_queue(void);    // ...which this runs.
void udiff_free(void *pointer);

// Snapshots: UTF-8 JSON, except udiff_rows and the *_ranges calls (packed int32, see bridge.h).
char *udiff_state_json(void);
char *udiff_document_json(void);
uint8_t *udiff_rows(int32_t *length);
// Writes up to `capacity` {start, length, capture} triples; returns the number of triples.
int32_t udiff_line_tokens(int32_t row, int32_t side, int32_t *out, int32_t capacity);

char *udiff_version(void);

// Text services.
int32_t udiff_find(const char *query, int32_t case_sensitive, int32_t **out);          // {row, side, start, length, navigable}
int32_t udiff_word_occurrences(const char *word, int32_t row, int32_t side, int32_t *out, int32_t capacity);  // {start, length}
int32_t udiff_word_range(int32_t row, int32_t side, int32_t column, int32_t *start, int32_t *length);
char *udiff_identifier_at(int32_t row, int32_t side, int32_t column);
char *udiff_selection_text(int32_t side, int32_t row0, int32_t column0, int32_t row1, int32_t column1);
int32_t udiff_markdown_spans(const char *text, int32_t **out);  // {kind, open start, open len, content start, content len, close start, close len}

// Hover word. Each returns 1 if the highlighted word changed.
int32_t udiff_hover_word(const char *word_or_null);
int32_t udiff_pin_word(const char *word_or_null);
char *udiff_highlighted_word(void);

// Opening and navigating. Empty strings mean "not given".
void udiff_open_local(const char *path, const char *rev);
void udiff_open_remote(const char *url, const char *rev);
void udiff_open_pr(const char *reference, const char *repo);
void udiff_open_patch(const char *path);
void udiff_select_session(const char *id);
void udiff_close_session(const char *id);
void udiff_select_commit(const char *sha);
void udiff_select_file(int32_t file);
void udiff_clear_error(void);
void udiff_set_context_lines(int32_t lines);
void udiff_set_font_size(double size);

// Hidden sections. `row` indexes the latest udiff_rows snapshot.
enum { UDIFF_EXPAND_DOWN_10, UDIFF_EXPAND_DOWN_BLOCK, UDIFF_EXPAND_ALL, UDIFF_EXPAND_UP_BLOCK, UDIFF_EXPAND_UP_10 };
void udiff_expand_row(int32_t row, int32_t action);
void udiff_expand_file(int32_t file, int32_t expanded);

// Images. mode: 0 side by side, 1 pixel diff, 2 compare. which: 0 old, 1 new, 2 pixel diff.
void udiff_set_image_mode(int32_t file, int32_t mode);
void udiff_set_compare_new(int32_t file, int32_t show_new);
void udiff_request_image(int32_t file, int32_t which, int32_t request);

// Review comments. One draft or edit is open at a time.
void udiff_begin_comment(int32_t row, int32_t side);
void udiff_edit_comment(const char *id);
void udiff_delete_comment(const char *id);
void udiff_set_draft(const char *text);
void udiff_save_draft(void);
void udiff_cancel_draft(void);
char *udiff_review_markdown(void);
void udiff_submit_review(void);

#ifdef __cplusplus
}
#endif
