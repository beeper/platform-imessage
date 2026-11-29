import Foundation
import PlatformSDK

func unarchiveKeyedPayload(_ plist: Any) -> Any? {
    guard let archive = plist as? JSONObject,
          archive["$archiver"] as? String == "NSKeyedArchiver",
          let objects = archive["$objects"] as? [Any],
          let root = archive.dictionary("$top")?["root"] else {
        return nil
    }
    var unarchiver = KeyedPayloadUnarchiver(objects: objects)
    return unarchiver.unarchive(root)
}

private struct KeyedPayloadUnarchiver {
    let objects: [Any]
    private var visiting = Set<Int>()
    private var cache: [Int: Any?] = [:]

    mutating func unarchive(_ value: Any) -> Any? {
        if let uid = keyedArchiveUID(value) {
            return unarchiveObject(at: uid)
        }

        switch value {
        case let string as String where string == "$null":
            return NSNull()
        case let dictionary as JSONObject:
            return unarchive(dictionary)
        case let array as JSONArray:
            return array.compactMap { unarchive($0) }
        default:
            return value
        }
    }

    private mutating func unarchiveObject(at index: Int) -> Any? {
        guard objects.indices.contains(index) else {
            return nil
        }
        if let cached = cache[index] {
            return cached
        }
        guard visiting.insert(index).inserted else {
            return nil
        }
        defer { visiting.remove(index) }

        let result = unarchive(objects[index])
        cache[index] = result
        return result
    }

    private mutating func unarchive(_ dictionary: JSONObject) -> JSONObject {
        var result = JSONObject()
        for (key, child) in dictionary {
            if key == "$classes", let classes = child as? [Any] {
                result[key] = classes
                continue
            }
            guard let mapped = unarchive(child) else {
                continue
            }
            result[key] = value(mapped, forArchiveKey: key)
        }
        return result
    }

    private func value(_ mapped: Any, forArchiveKey key: String) -> Any {
        guard key == "NS.objects",
              let dictionary = mapped as? JSONObject else {
            return mapped
        }
        return dictionary
            .sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }
            .map(\.value)
    }
}

private let keyedArchiveUIDRegex = try! NSRegularExpression(pattern: #"\{value = (\d+)\}"#)

/// `CFKeyedArchiverUID` has no public type-ID getter, so read it off the root UID of a real archive.
private let keyedArchiveUIDTypeID: CFTypeID? = {
    guard let data = try? NSKeyedArchiver.archivedData(withRootObject: NSNull(), requiringSecureCoding: false),
          let archive = try? PropertyListSerialization.propertyList(from: data, format: nil) as? JSONObject,
          let root = archive.dictionary("$top")?["root"] else {
        return nil
    }
    return CFGetTypeID(root as AnyObject)
}()

func keyedArchiveUID(_ value: Any) -> Int? {
    if let dictionary = value as? JSONObject, dictionary.count == 1 {
        return dictionary.int("CF$UID")
    }
    guard let keyedArchiveUIDTypeID, CFGetTypeID(value as AnyObject) == keyedArchiveUIDTypeID else {
        return nil
    }
    let description = String(describing: value)
    guard let match = description.firstMatch(against: keyedArchiveUIDRegex),
          let uid = Int(match[1]) else {
        return nil
    }
    return uid
}

func unwrapDictionary(_ value: Any) -> JSONObject? {
    guard let dictionary = value as? JSONObject else {
        return nil
    }
    guard let keys = dictionary["NS.keys"] as? [Any],
          let objects = dictionary["NS.objects"] as? [Any] else {
        return value as? JSONObject
    }
    var result = JSONObject()
    for (key, object) in zip(keys, objects) {
        guard let key = key as? String else {
            continue
        }
        result[key] = object
    }
    return result
}

func normalizeFoundationObject(_ value: Any) -> Any {
    switch value {
    case let dictionary as JSONObject:
        return dictionary.reduce(into: JSONObject()) { result, element in
            result[element.key] = normalizeFoundationObject(element.value)
        }
    case let dictionary as NSDictionary:
        var result = JSONObject()
        for (rawKey, rawValue) in dictionary {
            guard let key = rawKey as? String else {
                continue
            }
            result[key] = normalizeFoundationObject(rawValue)
        }
        return result
    case let array as JSONArray:
        return array.map(normalizeFoundationObject)
    case let array as NSArray:
        return array.map(normalizeFoundationObject)
    case let url as URL:
        return ["NS.relative": url.absoluteString]
    case let url as NSURL:
        return ["NS.relative": url.absoluteString ?? ""]
    case let data as Data:
        return data.dataURL
    case let data as NSData:
        return data.dataURL
    default:
        return value
    }
}
