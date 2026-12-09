// The app bundle pins the transcribe.cpp header and runtime.
#include "transcribe.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct cohere_nano {
    struct transcribe_model *model;
    struct transcribe_session *session;
};

// Set at process exit so a run in progress stops instead of holding the
// engine lock (and quitting) until it finishes.
static atomic_int exit_requested;

// Set from any thread to stop the run in progress between decode steps.
// Static, not in the engine: at most one engine is open and runs are
// serialized, and a cancel can race close_at_exit freeing the engine, so the
// cancel calls must never touch engine memory.
static atomic_int cancel_requested;

static bool should_abort(void *user_data) {
    (void)user_data;
    return atomic_load(&exit_requested) != 0 || atomic_load(&cancel_requested) != 0;
}

static pthread_mutex_t engine_lock = PTHREAD_MUTEX_INITIALIZER;
static struct cohere_nano *active_engine;
static bool cleanup_registered;
static bool log_configured;
static bool exiting;

static void free_engine(struct cohere_nano *engine) {
    if (!engine) return;
    transcribe_session_free(engine->session);
    transcribe_model_free(engine->model);
    free(engine);
}

// Swift's static actor may still own the session when native Metal teardown
// starts. Close it first, even if macOS exits without unloading the actor.
static void close_at_exit(void) {
    atomic_store(&exit_requested, 1);
    pthread_mutex_lock(&engine_lock);
    exiting = true;
    free_engine(active_engine);
    active_engine = NULL;
    pthread_mutex_unlock(&engine_lock);
}

void transcripted_cohere_nano_close(struct cohere_nano *engine) {
    pthread_mutex_lock(&engine_lock);
    if (engine == active_engine) {
        free_engine(active_engine);
        active_engine = NULL;
    }
    pthread_mutex_unlock(&engine_lock);
}

static struct cohere_nano *open_engine(const char *path) {
    if (!log_configured) {
        transcribe_log_set(NULL, NULL);
        log_configured = true;
    }
    if (transcribe_init_backends_ex(NULL) != TRANSCRIBE_OK) return NULL;
    if (!cleanup_registered) {
        if (atexit(close_at_exit) != 0) return NULL;
        cleanup_registered = true;
    }

    struct cohere_nano *engine = calloc(1, sizeof(*engine));
    if (!engine) return NULL;

    struct transcribe_model_load_params load;
    transcribe_model_load_params_init(&load);
    load.backend = TRANSCRIBE_BACKEND_METAL;

    struct transcribe_session_params options;
    transcribe_session_params_init(&options);
    options.n_threads = 4;

    if (transcribe_model_load_file(path, &load, &engine->model) != TRANSCRIBE_OK ||
        transcribe_session_init(engine->model, &options, &engine->session) != TRANSCRIBE_OK) {
        free_engine(engine);
        return NULL;
    }
    transcribe_set_abort_callback(engine->session, should_abort, engine);
    return engine;
}

struct cohere_nano *transcripted_cohere_nano_open(const char *path) {
    pthread_mutex_lock(&engine_lock);
    struct cohere_nano *engine = NULL;
    if (!exiting && !active_engine) active_engine = engine = open_engine(path);
    pthread_mutex_unlock(&engine_lock);
    return engine;
}

// Asks the run in progress, if any, to stop. Safe from any thread, even after
// the engine was freed (it never dereferences `engine`); the Swift session
// clears it before each run.
void transcripted_cohere_nano_cancel(struct cohere_nano *engine) {
    (void)engine;
    atomic_store(&cancel_requested, 1);
}

void transcripted_cohere_nano_reset_cancel(struct cohere_nano *engine) {
    (void)engine;
    atomic_store(&cancel_requested, 0);
}

// The caller owns the returned copy. Native session text stays inside the lock.
// `language` NULL lets the model detect it. `style` is a
// transcribe_transcript_style. `status` gets the transcribe_status of the run
// (or -1 when the engine was already closed). Truncated or repetitive output
// still leaves a readable transcript (transcribe.h), so it is returned with
// its status; NULL means there is no text.
char *transcripted_cohere_nano_run(struct cohere_nano *engine, const float *pcm, int count,
                                   int style, const char *language, int *status) {
    struct transcribe_run_params options;
    transcribe_run_params_init(&options);
    options.language = language;
    options.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
    options.transcript_style = (enum transcribe_transcript_style)style;

    pthread_mutex_lock(&engine_lock);
    char *result = NULL;
    int run_status = -1;
    if (engine && engine == active_engine) {
        run_status = transcribe_run(engine->session, pcm, count, &options);
        if (run_status == TRANSCRIBE_OK || run_status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED
            || run_status == TRANSCRIBE_ERR_OUTPUT_REPETITION) {
            const char *text = transcribe_full_text(engine->session);
            result = strdup(text ? text : "");
        }
    }
    pthread_mutex_unlock(&engine_lock);
    if (status) *status = run_status;
    return result;
}
