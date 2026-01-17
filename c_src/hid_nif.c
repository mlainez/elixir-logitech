#include <erl_nif.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <sys/select.h>

#define HID_BUFFER_SIZE 32

// Write HID request (no read) - like Solaar's write()
static ERL_NIF_TERM hid_write(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    char path[256];
    unsigned char request[HID_BUFFER_SIZE];
    unsigned int request_len;

    // Check if we can get the path as a string or binary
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

    int fd = open(path, O_RDWR);
    if (fd < 0) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }

    ssize_t written = write(fd, request, request_len);
    close(fd);

    if (written != (ssize_t)request_len) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "write failed", ERL_NIF_LATIN1));
    }

    return enif_make_atom(env, "ok");
}

// Read one HID response (blocking with timeout) - like Solaar's _read()
static ERL_NIF_TERM hid_read(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    char path[256];
    int timeout_ms;

    // Check if we can get the path as a string or binary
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

    int fd = open(path, O_RDWR);
    if (fd < 0) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }

    // Wait for data with timeout
    fd_set readfds;
    struct timeval tv;
    FD_ZERO(&readfds);
    FD_SET(fd, &readfds);
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;

    int sel = select(fd + 1, &readfds, NULL, NULL, &tv);
    if (sel < 0) {
        close(fd);
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }
    if (sel == 0) {
        // Timeout - return nil like Solaar
        close(fd);
        return enif_make_atom(env, "nil");
    }

    unsigned char response[HID_BUFFER_SIZE];
    ssize_t nread = read(fd, response, sizeof(response));
    close(fd);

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

static ErlNifFunc nif_funcs[] = {
    {"hid_write", 2, hid_write},
    {"hid_read", 2, hid_read},
    {"hid_io_sync", 3, hid_io_sync}
};

ERL_NIF_INIT(Elixir.LogitechReceiver.HID, nif_funcs, NULL, NULL, NULL, NULL)
