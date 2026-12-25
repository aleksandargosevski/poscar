// Small previews of image and PDF attachments. Any thread may call these.
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

enum { MAX_PIXELS = 360 };

static NSString *text(const uint8_t *bytes, size_t len) { return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @""; }

static CGImageRef image_preview(CFDataRef data) CF_RETURNS_RETAINED;
static CGImageRef image_preview(CFDataRef data) {
    CGImageSourceRef source = CGImageSourceCreateWithData(data, NULL);
    if (!source) return NULL;
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform : @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize : @(MAX_PIXELS),
    };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (CFDictionaryRef)options);
    CFRelease(source);
    return image;
}

static CGContextRef canvas(size_t width, size_t height, void *pixels) CF_RETURNS_RETAINED;
static CGContextRef canvas(size_t width, size_t height, void *pixels) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(space);
    if (!context) return NULL;
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    return context;
}

static CGImageRef pdf_preview(CFDataRef data) CF_RETURNS_RETAINED;
static CGImageRef pdf_preview(CFDataRef data) {
    CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
    CGPDFDocumentRef document = CGPDFDocumentCreateWithProvider(provider);
    CGDataProviderRelease(provider);
    CGPDFPageRef page = document ? CGPDFDocumentGetPage(document, 1) : NULL;
    CGRect box = page ? CGPDFPageGetBoxRect(page, kCGPDFCropBox) : CGRectZero;
    CGImageRef image = NULL;
    if (box.size.width > 0 && box.size.height > 0) {
        CGFloat scale = MAX_PIXELS / MAX(box.size.width, box.size.height);
        CGContextRef context = canvas(MAX(box.size.width * scale, 1), MAX(box.size.height * scale, 1), NULL);
        if (context) {
            CGContextScaleCTM(context, scale, scale);
            CGContextTranslateCTM(context, -box.origin.x, -box.origin.y);
            CGContextDrawPDFPage(context, page);
            image = CGBitmapContextCreateImage(context);
            CGContextRelease(context);
        }
    }
    CGPDFDocumentRelease(document);
    return image;
}

// Senders often call files `application/octet-stream`, so the extension decides as well. Returns
// the length of the JPEG in `out`, 0 when there is no preview.
uint64_t poscar_thumbnail(const uint8_t *bytes, size_t len, const uint8_t *mime, size_t mime_len, const uint8_t *extension, size_t extension_len, uint8_t *out, size_t cap) {
    @autoreleasepool {
        UTType *named = [UTType typeWithMIMEType:text(mime, mime_len)], *by_extension = [UTType typeWithFilenameExtension:text(extension, extension_len)];
        BOOL is_pdf = [named conformsToType:UTTypePDF] || [by_extension conformsToType:UTTypePDF];
        BOOL is_image = [named conformsToType:UTTypeImage] || [by_extension conformsToType:UTTypeImage];
        if (!is_pdf && !is_image) return 0;
        NSData *data = [NSData dataWithBytesNoCopy:(void *)bytes length:len freeWhenDone:NO];
        CGImageRef image = is_pdf ? pdf_preview((__bridge CFDataRef)data) : image_preview((__bridge CFDataRef)data);
        if (!image) return 0;
        NSMutableData *jpeg = [NSMutableData new];
        CGImageDestinationRef destination = CGImageDestinationCreateWithData((CFMutableDataRef)jpeg, (CFStringRef)UTTypeJPEG.identifier, 1, NULL);
        BOOL is_made = NO;
        if (destination) {
            CGImageDestinationAddImage(destination, image, (CFDictionaryRef) @{ (id)kCGImageDestinationLossyCompressionQuality : @0.78 });
            is_made = CGImageDestinationFinalize(destination);
            CFRelease(destination);
        }
        CGImageRelease(image);
        if (!is_made || jpeg.length > cap) return 0;
        memcpy(out, jpeg.bytes, jpeg.length);
        return jpeg.length;
    }
}

// Fills `out` with `width` by `height` RGBA pixels: the preview scaled to cover them, its top kept.
int32_t poscar_thumbnail_pixels(const uint8_t *jpeg, size_t len, uint32_t width, uint32_t height, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (width == 0 || height == 0 || cap < (size_t)width * height * 4) return 0;
        CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)[NSData dataWithBytesNoCopy:(void *)jpeg length:len freeWhenDone:NO], NULL);
        CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
        if (source) CFRelease(source);
        CGContextRef context = image ? canvas(width, height, out) : NULL;
        if (context) {
            CGFloat w = CGImageGetWidth(image), h = CGImageGetHeight(image), scale = MAX(width / w, height / h);
            CGContextDrawImage(context, CGRectMake((width - w * scale) / 2, height - h * scale, w * scale, h * scale), image);
            CGContextRelease(context);
        }
        CGImageRelease(image);
        return context != NULL;
    }
}

// Fills `out` with RGBA pixels of a picture in the app's bundle, or anywhere when
// `name` is a full path.
int32_t poscar_resource_pixels(const uint8_t *name, size_t name_len, uint32_t width, uint32_t height, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *wanted = text(name, name_len);
        NSString *path = wanted.isAbsolutePath ? wanted : [NSBundle.mainBundle pathForResource:wanted ofType:nil];
        if (!path || cap < (size_t)width * height * 4) return 0;
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
        CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
        if (source) CFRelease(source);
        if (!image) return 0;
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context = CGBitmapContextCreate(out, width, height, 8, width * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(space);
        if (context) {
            CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
            CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
            CGContextRelease(context);
            // Quartz draws colours already multiplied by their alpha; the UI wants them plain.
            for (size_t i = 0; i < (size_t)width * height * 4; i += 4) {
                uint32_t alpha = out[i + 3];
                for (int c = 0; alpha > 0 && c < 3; c++) out[i + c] = MIN(out[i + c] * 255 / alpha, 255);
            }
        }
        CGImageRelease(image);
        return context != NULL;
    }
}
