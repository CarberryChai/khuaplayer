// Objective-C interface exposed to Swift.
// Keep C++ types out of this header because Swift cannot bridge them.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SPSmb2ShareInfo : NSObject
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy, nullable) NSString *remark;
@end

@interface SPSmb2DirectoryEntry : NSObject
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, getter=isDirectory) BOOL directory;
@property (nonatomic, readonly) int64_t size;
@property (nonatomic, readonly, nullable) NSDate *modifiedDate;
@end

/// Synchronous libsmb2 directory and share enumeration helper.
/// Callers in Swift should dispatch these calls off the main actor.
@interface SPSmb2ClientBridge : NSObject

+ (nullable NSArray<SPSmb2ShareInfo *> *)listSharesOnHost:(NSString *)host
                                                     port:(uint16_t)port
                                                 username:(nullable NSString *)username
                                                 password:(nullable NSString *)password
                                                   domain:(nullable NSString *)domain
                                                    error:(NSError **)error;

+ (nullable NSArray<SPSmb2DirectoryEntry *> *)listDirectoryOnHost:(NSString *)host
                                                             port:(uint16_t)port
                                                            share:(NSString *)share
                                                             path:(nullable NSString *)path
                                                         username:(nullable NSString *)username
                                                         password:(nullable NSString *)password
                                                           domain:(nullable NSString *)domain
                                                            error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
