#import <Foundation/Foundation.h>

/// Decodes a string that is stored XOR-masked in the binary, so the literal
/// never appears in `strings` output.
NSString *NVName(const unsigned char *bytes, size_t length, unsigned char key);
