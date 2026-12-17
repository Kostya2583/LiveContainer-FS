//
//  FlekDeviceRecord.swift
//  LiveContainerSwiftUI
//
//  A device as FlekSt0re's database files it, under the number the UDID
//  profile's lookup gives: its UDID, the services it has, Premium among them
//  with the day it ends, and the stream its apps are signed on.
//
//  A copy FlekSt0re did not sign reads it after the UDID profile's lookup,
//  for the UDID its Premium is then asked about by. A copy it signed reads it
//  for the stream, as FlekDeck's update is signed there (FlekSelfInstall).
//  The record is answered for by number with nothing else asked, so anyone
//  with the number can read it. The number a copy goes by is the one its own
//  profile request was answered with, or the status service's answer.
//

import Foundation

struct FlekDeviceRecord: Decodable {
    let udid: String
    /// When Premium ends, as the status service writes its end dates, or nil
    /// without Premium. The latest of the record's Premium entries, where it
    /// has more than one.
    let premiumEnd: String?
    /// The stream FlekSt0re signs this device's apps on, which its signing
    /// server asks for: the first one that is active and not revoked. Nil
    /// where the record has none.
    let streamID: Int?

    private enum CodingKeys: String, CodingKey {
        case udid
        case service
        case stream
    }

    /// One of the record's streams: a developer account's certificate that
    /// apps are signed with. Each field is taken however it is written, a
    /// number as text say, and one that can't be read leaves the stream out.
    private struct Stream: Decodable {
        let id: Int?
        /// Active, and not revoked: `rip_date` is the day a certificate died.
        let isLive: Bool

        private enum CodingKeys: String, CodingKey {
            case id
            case active
            case ripDate = "rip_date"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = Self.number(in: container, for: .id)
            let isActive = Self.number(in: container, for: .active).map { $0 != 0 }
                ?? (try? container.decode(Bool.self, forKey: .active))
                ?? false
            let ripDate = ((try? container.decode(String.self, forKey: .ripDate)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            isLive = isActive && ripDate.isEmpty
        }

        private static func number(in container: KeyedDecodingContainer<CodingKeys>, for key: CodingKeys) -> Int? {
            if let number = try? container.decode(Int.self, forKey: key) {
                return number
            }
            return (try? container.decode(String.self, forKey: key)).flatMap { Int($0) }
        }
    }

    /// One of the services on the record. Premium is the one named "premium".
    /// Each field is taken only where it is text, so that one of another
    /// kind does not cost the whole list.
    private struct Service: Decodable {
        let name: String?
        let endDate: String?

        private enum CodingKeys: String, CodingKey {
            case name
            case endDate = "end_date"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try? container.decode(String.self, forKey: .name)
            endDate = try? container.decode(String.self, forKey: .endDate)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        udid = ((try? container.decode(String.self, forKey: .udid)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The Premium entry that ends last. One whose end cannot be read is no
        // Premium rather than Premium without end, and so is a list that
        // cannot be read.
        let services = (try? container.decode([Service].self, forKey: .service)) ?? []
        let latest = services
            .filter { $0.name == "premium" }
            .compactMap { $0.endDate.flatMap(DateFormatter.deviceServiceDate(from:)) }
            .max()
        premiumEnd = latest.map { DateFormatter.deviceServiceFormatter.string(from: $0) }
        // A list, as the record has it; one by itself is taken as well.
        let streams = (try? container.decode([Stream].self, forKey: .stream))
            ?? (try? container.decode(Stream.self, forKey: .stream)).map { [$0] }
            ?? []
        streamID = streams.first { $0.isLive && $0.id != nil }?.id
    }

    /// The record of the device filed under `number`, or nil where there is
    /// no answer.
    static func fetch(number: Int) async -> FlekDeviceRecord? {
        guard let url = URL(string: "\(FlekStoreAPI.base)/device/status/\(number)") else {
            return nil
        }
        // Never from a cache: Premium bought a moment ago has to show.
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONDecoder().decode(FlekDeviceRecord.self, from: data)
    }
}
