// The app bundle pins the transcribe.cpp header and runtime.
#include "transcribe.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

struct cohere_nano {
    struct transcribe_model *model;
    struct transcribe_session *session;
};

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
    return engine;
}

struct cohere_nano *transcripted_cohere_nano_open(const char *path) {
    pthread_mutex_lock(&engine_lock);
    struct cohere_nano *engine = NULL;
    if (!exiting && !active_engine) active_engine = engine = open_engine(path);
    pthread_mutex_unlock(&engine_lock);
    return engine;
}

// The caller owns the returned copy. Native session text stays inside the lock.
char *transcripted_cohere_nano_decode(struct cohere_nano *engine, const float *pcm, int count, int clean_text) {
    struct transcribe_run_params options;
    transcribe_run_params_init(&options);
    options.language = NULL;
    options.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
    options.transcript_style = clean_text
        ? TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN : TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM;

    pthread_mutex_lock(&engine_lock);
    char *result = NULL;
    if (engine && engine == active_engine
        && transcribe_run(engine->session, pcm, count, &options) == TRANSCRIBE_OK) {
        result = strdup(transcribe_full_text(engine->session));
    }
    pthread_mutex_unlock(&engine_lock);
    return result;
}
