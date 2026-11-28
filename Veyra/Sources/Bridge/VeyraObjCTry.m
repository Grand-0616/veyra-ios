#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// JSON 序列化 ObjC 护栏。
/// NSJSONSerialization 对非法顶层类型抛 NSException（Swift 的 try? 接不住），
/// 这里用 @try/@catch 兜底，任何异常都返回 nil。
NSData * _Nullable veyra_jsonData(id _Nullable obj, NSJSONWritingOptions opts) {
    @try {
        return [NSJSONSerialization dataWithJSONObject:obj options:opts error:NULL];
    } @catch (NSException *exception) {
        return nil;
    }
}

id _Nullable veyra_jsonObject(NSData *data, NSJSONReadingOptions opts) {
    @try {
        return [NSJSONSerialization JSONObjectWithData:data options:opts error:NULL];
    } @catch (NSException *exception) {
        return nil;
    }
}

NS_ASSUME_NONNULL_END
