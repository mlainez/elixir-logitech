MIX_APP_PATH ?= $(PWD)
CC ?= cc

# Find Erlang installation
ERL_INTERFACE_DIR = $(shell erl -noshell -eval 'io:format("~s~n", [code:lib_dir(erl_interface)])' -s init stop)
ERL_EI_INCLUDE_DIR = $(ERL_INTERFACE_DIR)/include
ERL_EI_LIB_DIR = $(ERL_INTERFACE_DIR)/lib

CFLAGS ?= -fPIC -Wall -O2
ERL_CFLAGS ?= -I$(ERL_EI_INCLUDE_DIR)
ERL_LDFLAGS ?= -L$(ERL_EI_LIB_DIR) -lei

PRIV_DIR ?= $(MIX_APP_PATH)/priv
NIF_SO ?= $(PRIV_DIR)/hid_nif.so

C_SRC_DIR ?= c_src
C_SRC ?= $(C_SRC_DIR)/hid_nif.c

UNAME_SYS := $(shell uname -s)

ifeq ($(UNAME_SYS), Linux)
	LDFLAGS += -shared
endif

ifeq ($(UNAME_SYS), Darwin)
	LDFLAGS += -bundle
endif

all: $(NIF_SO)

$(PRIV_DIR):
	mkdir -p $(PRIV_DIR)

$(NIF_SO): $(PRIV_DIR) $(C_SRC)
	$(CC) $(CFLAGS) $(ERL_CFLAGS) -fPIC -c $(C_SRC) -o $(C_SRC_DIR)/hid_nif.o
	$(CC) -shared $(LDFLAGS) $(ERL_LDFLAGS) -o $(NIF_SO) $(C_SRC_DIR)/hid_nif.o -lpthread

clean:
	rm -f $(C_SRC_DIR)/*.o $(NIF_SO)
