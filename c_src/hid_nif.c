#include <erl_nif.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <sys/select.h>
#include <pthread.h>

#define HID_BUFFER_SIZE 32
#define MAX_HANDLES 32

// Handle management structure
typedef struct {
    int fd;
    char path[256];
    pthread_mutex_t lock;
    int in_use;
} hid_handle_t;

static hid_handle_t handles[MAX_HANDLES];
static pthread_mutex_t handles_lock = PTHREAD_MUTEX_INITIALIZER;
static int handles_initialized = 0;

// Initialize handles array
static void init_handles() {
    if (!handles_initialized) {
        pthread_mutex_lock(&handles_lock);
        if (!handles_initialized) {
            for (int i = 0; i < MAX_HANDLES; i++) {
                handles[i].fd = -1;
                handles[i].path[0] = '\0';
                pthread_mutex_init(&handles[i].lock, NULL);
                handles[i].in_use = 0;
            }
            handles_initialized = 1;
        }
        pthread_mutex_unlock(&handles_lock);
    }
}

// Get or create a handle for a device path
static hid_handle_t* get_handle(const char* path) {
    init_handles();
    
    pthread_mutex_lock(&handles_lock);
    
    // First, look for existing handle
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (handles[i].in_use && strcmp(handles[i].path, path) == 0) {
            pthread_mutex_unlock(&handles_lock);
            return &handles[i];
        }
    }
    
    // Find empty slot
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (!handles[i].in_use) {
            handles[i].in_use = 1;
            strncpy(handles[i].path, path, sizeof(handles[i].path) - 1);
            handles[i].path[sizeof(handles[i].path) - 1] = '\0';
            
            // Open the device
            handles[i].fd = open(path, O_RDWR | O_NONBLOCK);
            if (handles[i].fd < 0) {
                handles[i].in_use = 0;
                pthread_mutex_unlock(&handles_lock);
                return NULL;
            }
            
            pthread_mutex_unlock(&handles_lock);
            return &handles[i];
        }
    }
    
    pthread_mutex_unlock(&handles_lock);
    return NULL; // No free slots
}

// Write HID request - keeps handle open
static ERL_NIF_TERM hid_write(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    char path[256];
    unsigned char request[HID_BUFFER_SIZE];
    unsigned int request_len;

    // Get path
    ErlNifBinary path_bin;
    if (enif_inspect_binary(env, argv[0], &path_bin)) {
        if (path_bin.size >= sizeof(path)) {
            return enif_make_badarg(env);
        }
        memcpy(path, path_bin.data, path_bin.size);
        path[path_bin.size] = '\0';
    } else if (!enif_get_string(env, argv[0], path, sizeof(path), ERL_NIF_LATIN1)) {
        return enif_make_badarg(env);
    }

    if (!enif_get_list_length(env, argv[1], &request_len) ||
        request_len > HID_BUFFER_SIZE) {
        return enif_make_badarg(env);
    }

    // Convert Erlang list to byte array
    ERL_NIF_TERM head, tail = argv[1];
    for (unsigned int i = 0; i < request_len; i++) {
        if (!enif_get_list_cell(env, tail, &head, &tail)) {
            return enif_make_badarg(env);
        }
        int byte;
        if (!enif_get_int(env, head, &byte)) {
            return enif_make_badarg(env);
        }
        request[i] = (unsigned char)byte;
    }

    // Get persistent handle
    hid_handle_t* handle = get_handle(path);
    if (!handle) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "Failed to open device", ERL_NIF_LATIN1));
    }

    pthread_mutex_lock(&handle->lock);
    
    ssize_t written = write(handle->fd, request, request_len);
    int write_errno = errno;  // Save errno immediately
    
    pthread_mutex_unlock(&handle->lock);

    if (written != (ssize_t)request_len) {
        char error_msg[128];
        snprintf(error_msg, sizeof(error_msg), "write failed: %s (errno=%d, written=%zd/%u)", 
                 strerror(write_errno), write_errno, written, request_len);
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, error_msg, ERL_NIF_LATIN1));
    }

    return enif_make_atom(env, "ok");
}

// Read one HID response (blocking with timeout)
static ERL_NIF_TERM hid_read(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    char path[256];
    int timeout_ms;

    // Get path
    ErlNifBinary path_bin;
    if (enif_inspect_binary(env, argv[0], &path_bin)) {
        if (path_bin.size >= sizeof(path)) {
            return enif_make_badarg(env);
        }
        memcpy(path, path_bin.data, path_bin.size);
        path[path_bin.size] = '\0';
    } else if (!enif_get_string(env, argv[0], path, sizeof(path), ERL_NIF_LATIN1)) {
        return enif_make_badarg(env);
    }

    if (!enif_get_int(env, argv[1], &timeout_ms)) {
        return enif_make_badarg(env);
    }

    // Get persistent handle
    hid_handle_t* handle = get_handle(path);
    if (!handle) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "Failed to open device", ERL_NIF_LATIN1));
    }

    pthread_mutex_lock(&handle->lock);

    // Wait for data with timeout
    fd_set readfds;
    struct timeval tv;
    FD_ZERO(&readfds);
    FD_SET(handle->fd, &readfds);
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;

    int sel = select(handle->fd + 1, &readfds, NULL, NULL, &tv);
    if (sel < 0) {
        pthread_mutex_unlock(&handle->lock);
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }
    if (sel == 0) {
        pthread_mutex_unlock(&handle->lock);
        return enif_make_atom(env, "nil");
    }

    unsigned char response[HID_BUFFER_SIZE];
    ssize_t nread = read(handle->fd, response, sizeof(response));
    
    pthread_mutex_unlock(&handle->lock);

    if (nread < 0) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }

    // Return response as binary
    ErlNifBinary response_bin;
    if (!enif_alloc_binary(nread, &response_bin)) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "Memory allocation failed", ERL_NIF_LATIN1));
    }

    memcpy(response_bin.data, response, nread);
    return enif_make_tuple2(env,
        enif_make_atom(env, "ok"),
        enif_make_binary(env, &response_bin));
}

// Legacy combined version for backward compatibility
static ERL_NIF_TERM hid_io_sync(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    // Call write first
    ERL_NIF_TERM write_result = hid_write(env, argc, argv);
    if (!enif_is_atom(env, write_result)) {
        return write_result; // Return error from write
    }

    // Then read once with timeout from 3rd argument
    ERL_NIF_TERM read_args[2];
    read_args[0] = argv[0]; // path
    read_args[1] = argv[2]; // timeout

    return hid_read(env, 2, read_args);
}

// Cleanup function called when NIF is unloaded
static void cleanup_handles(ErlNifEnv* env, void* priv_data) {
    pthread_mutex_lock(&handles_lock);
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (handles[i].in_use && handles[i].fd >= 0) {
            close(handles[i].fd);
            handles[i].fd = -1;
            handles[i].in_use = 0;
        }
        pthread_mutex_destroy(&handles[i].lock);
    }
    pthread_mutex_unlock(&handles_lock);
    pthread_mutex_destroy(&handles_lock);
}

static ErlNifFunc nif_funcs[] = {
    {"hid_write_nif", 2, hid_write},
    {"hid_read_nif", 2, hid_read},
    {"hid_io_sync_nif", 3, hid_io_sync}
};

ERL_NIF_INIT(Elixir.LogitechReceiver.HID, nif_funcs, NULL, NULL, NULL, cleanup_handles)
