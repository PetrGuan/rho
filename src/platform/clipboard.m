#import <AppKit/AppKit.h>

// 0: requested representation absent, 1: delivered, -1: transfer failed.
typedef int (*RhoPush)(void *, const void *, size_t);

int rho_clipboard_copy(const void *bytes, size_t length) {
    @autoreleasepool {
        @try {
            NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
            NSPasteboard *board = NSPasteboard.generalPasteboard;
            if (!text || !board) return 0;
            [board clearContents];
            return [board setString:text forType:NSPasteboardTypeString] ? 1 : 0;
        } @catch (NSException *exception) {
            return 0;
        }
    }
}

int rho_clipboard_read(int kind, void *ctx, RhoPush push) {
    @autoreleasepool {
        @try {
            NSPasteboard *board = NSPasteboard.generalPasteboard;
            if (!board) return -1;
            NSInteger revision = board.changeCount;
            NSArray<NSPasteboardItem *> *items = board.pasteboardItems;
            if (!items) return -1;
            NSPasteboardType type = kind == 0 ? NSPasteboardTypeString :
                kind == 1 ? NSPasteboardTypePNG : NSPasteboardTypeFileURL;
            int delivered = 0;
            for (NSPasteboardItem *item in items) {
                if (![item.types containsObject:type]) continue;
                NSData *bytes = kind == 1 ? [item dataForType:type] :
                    [[item stringForType:type] dataUsingEncoding:NSUTF8StringEncoding];
                if (!bytes || !push(ctx, bytes.bytes, bytes.length)) return -1;
                delivered = 1;
                if (kind != 2) break;
            }
            return revision == board.changeCount ? delivered : -1;
        } @catch (NSException *exception) {
            return -1;
        }
    }
}
