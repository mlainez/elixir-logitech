#include "erl_nif.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/select.h>
#include <sys/time.h>
#include <unistd.h>

#define HID_BUFFER_SIZE 64
#define MAX_PATH_LEN 256
#define PING_TIMEOUT_MS 500  // 500ms timeout for ping responses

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

// Read responses in a loop until we get one for our device or timeout
    // Like Solaar: keep reading and filtering until we get the right response
    struct timeval start_time, current_time;
    gettimeofday(&start_time, NULL);

    unsigned char response[HID_BUFFER_SIZE];
    ssize_t bytes_read = 0;

    // Extract expected device from request (byte 1)
    unsigned char expected_device = request.data[1];

    while (1) {
        // Calculate remaining timeout
        gettimeofday(&current_time, NULL);
        long elapsed_ms = (current_time.tv_sec - start_time.tv_sec) * 1000 +
                         (current_time.tv_usec - start_time.tv_usec) / 1000;

        if (elapsed_ms >= PING_TIMEOUT_MS) {
            close(fd);
            return enif_make_tuple2(env,
                enif_make_atom(env, "error"),
                enif_make_string(env, "HID read timeout", ERL_NIF_LATIN1));
        }

        long remaining_ms = PING_TIMEOUT_MS - elapsed_ms;

        // Wait for data with remaining timeout
        fd_set readfds;
        struct timeval tv;
        FD_ZERO(&readfds);
        FD_SET(fd, &readfds);
        tv.tv_sec = remaining_ms / 1000;
        tv.tv_usec = (remaining_ms % 1000) * 1000;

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
            // Timeout
            close(fd);
            return enif_make_tuple2(env,
                enif_make_atom(env, "error"),
                enif_make_string(env, "HID read timeout", ERL_NIF_LATIN1));
        }

        // Read one message
        do {
            bytes_read = read(fd, response, HID_BUFFER_SIZE);
        } while (bytes_read < 0 && errno == EINTR);

        if (bytes_read < 0) {
            close(fd);
            const char* err_msg = (errno == EPIPE) ? "Broken pipe" : strerror(errno);
            return enif_make_tuple2(env,
                enif_make_atom(env, "error"),
                enif_make_string(env, err_msg, ERL_NIF_LATIN1));
        }

        if (bytes_read == 0) {
            close(fd);
            return enif_make_tuple2(env,
                enif_make_atom(env, "error"),
                enif_make_string(env, "Device closed connection (EOF)", ERL_NIF_LATIN1));
        }

        // Check if this message is for our device
        // Format: [report_id, device_id, data...]
        if (bytes_read >= 2) {
            unsigned char reply_device = response[1];

            // Check if reply is for our device (or receiver 0xFF, or BT device 0x00)
            if (reply_device == expected_device ||
                reply_device == 0xFF ||
                reply_device == (expected_device ^ 0xFF)) {
                // This is a response for our request - return it
                // Elixir code will validate if it's the right one
                break;
            }

            // Not for our device, continue reading (ignore other device notifications)
        }

        // Continue loop to read next message
    }

    close(fd);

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
