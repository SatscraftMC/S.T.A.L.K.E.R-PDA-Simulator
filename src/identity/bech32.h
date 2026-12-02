#ifndef PDA_IDENTITY_BECH32_H
#define PDA_IDENTITY_BECH32_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* BIP-173 bech32 (the plain checksum, not bech32m) in the NIP-19 shape
   nostr uses: witness version 0 + 32-byte key = 53 payload groups, so an
   npub/nsec is always 64 characters and starts with npub1q... or nsec1q...

   bech32_encode("npub", key32, ...) - lower-case on the wire.
   bech32_decode(str, "nsec", ...)   - accepts that NIP-19 shape *and* the
   pre-v0.9.4 app shape (key without the version group) so every existing
   identity.nsec keeps loading; accepts upper-case as a whole, rejects
   mixed case (both per BIP-173). */

bool bech32_encode(const char * hrp, const uint8_t * data, size_t data_len,
                   char * out, size_t outn);

bool bech32_decode(const char * str, const char * hrp,
                   uint8_t * out, size_t outn, size_t * out_len);

#endif
