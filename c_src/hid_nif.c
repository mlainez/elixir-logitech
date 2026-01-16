#include "erl_nif.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/select.h>
#include <unistd.h>

#define HID_BUFFER_SIZE 64
#define MAX_PATH_LEN 256

typedef struct {
    int fd;
} HidDevice;

// Synchronous HID I/O: open -> write -> read -> close
static ERL_NIF_TERM hid_io_sync(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    if (argc != 2) {
        return enif_make_badarg(env);
    }

    // Get device path (binary in Elixir)
    ErlNifBinary device_bin;
    if (!enif_inspect_binary(env, argv[0], &device_bin)) {
        return enif_make_badarg(env);
    }

    if (device_bin.size >= MAX_PATH_LEN) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "Device path too long", ERL_NIF_LATIN1));
    }

    char device_path[MAX_PATH_LEN];
    memcpy(device_path, device_bin.data, device_bin.size);
    device_path[device_bin.size] = '\0';

    // Get request data (allow iodata)
    ErlNifBinary request;
    if (!enif_inspect_iolist_as_binary(env, argv[1], &request)) {
        return enif_make_badarg(env);
    }

    if (request.size == 0 || request.size > 20) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "Invalid request size", ERL_NIF_LATIN1));
    }

    // Open device with O_RDWR | O_SYNC for synchronous I/O
    int fd = open(device_path, O_RDWR | O_SYNC | O_CLOEXEC, 0);
    if (fd < 0) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }

    // Write request (handle EINTR and partial writes)
    size_t total_written = 0;
    while (total_written < request.size) {
        ssize_t n = write(fd, request.data + total_written, request.size - total_written);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return enif_make_tuple2(env,
                enif_make_atom(env, "error"),
                enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
        }
        total_written += (size_t)n;
    }

    // Wait for response with 200ms timeout
    fd_set readfds;
    struct timeval tv;
    FD_ZERO(&readfds);
    FD_SET(fd, &readfds);
    tv.tv_sec = 0;
    tv.tv_usec = 200000;

    int select_result;
    do {
        select_result = select(fd + 1, &readfds, NULL, NULL, &tv);
    } while (select_result < 0 && errno == EINTR);

    if (select_result < 0) {
        close(fd);
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }

    if (select_result == 0) {
        // Timeout - try read anyway (device might respond after timeout)
        close(fd);
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "Timeout", ERL_NIF_LATIN1));
    }

    // Read response
    unsigned char response[HID_BUFFER_SIZE];
    ssize_t bytes_read;

    do {
        bytes_read = read(fd, response, HID_BUFFER_SIZE);
    } while (bytes_read < 0 && errno == EINTR);

    close(fd);

    if (bytes_read <= 0) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, strerror(errno), ERL_NIF_LATIN1));
    }

    // Return response as binary
    ErlNifBinary response_bin;
    if (!enif_alloc_binary(bytes_read, &response_bin)) {
        return enif_make_tuple2(env,
            enif_make_atom(env, "error"),
            enif_make_string(env, "Memory allocation failed", ERL_NIF_LATIN1));
    }

    memcpy(response_bin.data, response, bytes_read);
    return enif_make_tuple2(env,
        enif_make_atom(env, "ok"),
        enif_make_binary(env, &response_bin));
}

static ErlNifFunc nif_funcs[] = {
    {"hid_io_sync", 2, hid_io_sync}
};

ERL_NIF_INIT(Elixir.LogitechReceiver.HID, nif_funcs, NULL, NULL, NULL, NULL)
