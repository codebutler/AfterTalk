// BoringSSL compatibility shim forwarding libdatachannel's <openssl/*.h> includes
// to swift-nio-ssl's statically linked, symbol-prefixed CNIOBoringSSL.
#ifndef CLIBDATACHANNEL_BORINGSSL_COMPAT_H
#define CLIBDATACHANNEL_BORINGSSL_COMPAT_H

#include <CNIOBoringSSL.h>
#include <CNIOBoringSSL_pem.h>

// BoringSSL disables TLS/DTLS renegotiation unconditionally and omits this flag.
#ifndef SSL_OP_NO_RENEGOTIATION
#define SSL_OP_NO_RENEGOTIATION 0
#endif

#ifndef SSL_OP_NO_COMPRESSION
#define SSL_OP_NO_COMPRESSION 0
#endif

#ifndef BIO_CTRL_DGRAM_QUERY_MTU
#define BIO_CTRL_DGRAM_QUERY_MTU 40
#endif

#ifndef OPENSSL_INIT_LOAD_SSL_STRINGS
#define OPENSSL_INIT_LOAD_SSL_STRINGS 0
#endif

#ifndef OPENSSL_INIT_LOAD_CRYPTO_STRINGS
#define OPENSSL_INIT_LOAD_CRYPTO_STRINGS 0
#endif

#ifndef SSL_CTX_set_ecdh_auto
#define SSL_CTX_set_ecdh_auto(ctx, onoff) (1)
#endif

#ifndef SSL_X509_LOOKUP
#define SSL_X509_LOOKUP 4
#endif

#endif // CLIBDATACHANNEL_BORINGSSL_COMPAT_H
