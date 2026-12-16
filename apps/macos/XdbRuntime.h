// XDeviceBridge C ABI 1, opaque handles owned by the calling process.
#ifndef SCRCTL_XDB_RUNTIME_H
#define SCRCTL_XDB_RUNTIME_H
#include <stdint.h>
typedef struct xdb_server xdb_server;
typedef struct xdb_client xdb_client;
typedef struct xdb_response xdb_response;
typedef void (*xdb_event_callback)(const char *, void *);
xdb_server *xdb_server_start(uint16_t, const char *);
uint16_t xdb_server_port(const xdb_server *);
int xdb_server_is_running(const xdb_server *);
void xdb_server_stop(xdb_server *);
xdb_client *xdb_client_connect(uint16_t, xdb_event_callback, void *);
int xdb_client_request(xdb_client *, const char *, const char *, xdb_response **);
void xdb_client_interrupt(xdb_client *);
void xdb_client_destroy(xdb_client *);
const char *xdb_response_json(const xdb_response *);
void xdb_response_destroy(xdb_response *);
#endif
