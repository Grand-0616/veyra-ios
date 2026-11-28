//
//  SafeJSON.swift
//  Veyra
//
//  JSON 序列化安全封装：经 VeyraObjCTry.m 的 @try/@catch 护栏，
//  NSJSONSerialization 抛 ObjC NSException 时返回 nil 而非 abort。
//

import Foundation

enum SafeJSON {
    static func data(withJSONObject obj: Any,
                     options: JSONSerialization.WritingOptions = []) -> Data? {
        let ns = veyra_jsonData(obj, options: options.rawValue)
        return ns as Data?
    }

    static func object(with data: Data,
                       options: JSONSerialization.ReadingOptions = []) -> Any? {
        veyra_jsonObject(data as NSData, options: options.rawValue)
    }
}
