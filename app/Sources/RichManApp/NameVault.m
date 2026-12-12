#import "NameVault.h"
#include <stdlib.h>
#include <string.h>

NSString *NVName(const unsigned char *bytes, size_t length, unsigned char key) {
    if (bytes == NULL || length == 0) return @"";
    char *buffer = malloc(length + 1);
    if (buffer == NULL) return @"";
    for (size_t i = 0; i < length; i++) {
        buffer[i] = (char)(bytes[i] ^ key);
    }
    buffer[length] = 0;
    NSString *text = [NSString stringWithUTF8String:buffer];
    memset(buffer, 0, length);
    free(buffer);
    return text ?: @"";
}
