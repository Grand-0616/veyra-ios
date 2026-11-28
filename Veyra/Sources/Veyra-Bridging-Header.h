#ifndef VEYRA_BRIDGING_HEADER_H
#define VEYRA_BRIDGING_HEADER_H

#import <Foundation/Foundation.h>

// VeyraObjCTry.m — JSON 序列化 ObjC 护栏（@try/@catch 兜 NSException）
FOUNDATION_EXPORT NSData * _Nullable veyra_jsonData(id _Nullable obj, NSJSONWritingOptions opts);
FOUNDATION_EXPORT id _Nullable veyra_jsonObject(NSData *data, NSJSONReadingOptions opts);

#endif /* VEYRA_BRIDGING_HEADER_H */
