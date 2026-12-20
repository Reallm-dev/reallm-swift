//
//  Routing.swift
//  Reallm
//

import Foundation

/// How much a model should reason before it answers. One scale for every provider:
/// Reallm maps it onto each model's own setting, and a level a model doesn't have
/// becomes the nearest one it does.
public enum Effort: String, Sendable, CaseIterable {
    /// Thinking off. On a model that always thinks, its lowest level.
    case off = "none"
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max
}

/// OpenRouter's provider routing, with OpenRouter's own field names
/// (https://openrouter.ai/docs/guides/routing/provider-selection).
/// Used only when a request goes to an OpenRouter provider; ignored everywhere else.
public struct OpenRouterOptions: Sendable, Equatable {
    public enum Sort: String, Sendable {
        case price, throughput, latency
    }

    public enum DataCollection: String, Sendable {
        case allow, deny
    }

    /// Highest price, in US dollars per million tokens (or per request or image).
    public struct MaxPrice: Sendable, Equatable {
        public var prompt: Decimal?
        public var completion: Decimal?
        public var request: Decimal?
        public var image: Decimal?

        public init(prompt: Decimal? = nil, completion: Decimal? = nil, request: Decimal? = nil, image: Decimal? = nil) {
            self.prompt = prompt
            self.completion = completion
            self.request = request
            self.image = image
        }
    }

    /// Providers to try first, in this order.
    public var order: [String]?
    /// Only these providers.
    public var only: [String]?
    /// Never these providers.
    public var ignore: [String]?
    public var sort: Sort?
    public var allowFallbacks: Bool?
    public var requireParameters: Bool?
    public var dataCollection: DataCollection?
    /// Only zero-data-retention endpoints.
    public var zdr: Bool?
    public var quantizations: [String]?
    public var maxPrice: MaxPrice?

    public init(
        order: [String]? = nil,
        only: [String]? = nil,
        ignore: [String]? = nil,
        sort: Sort? = nil,
        allowFallbacks: Bool? = nil,
        requireParameters: Bool? = nil,
        dataCollection: DataCollection? = nil,
        zdr: Bool? = nil,
        quantizations: [String]? = nil,
        maxPrice: MaxPrice? = nil
    ) {
        self.order = order
        self.only = only
        self.ignore = ignore
        self.sort = sort
        self.allowFallbacks = allowFallbacks
        self.requireParameters = requireParameters
        self.dataCollection = dataCollection
        self.zdr = zdr
        self.quantizations = quantizations
        self.maxPrice = maxPrice
    }

    /// OpenRouter's JSON names, only the fields that are set.
    var json: [String: Any] {
        var fields: [String: Any] = [:]
        fields["order"] = order
        fields["only"] = only
        fields["ignore"] = ignore
        fields["sort"] = sort?.rawValue
        fields["allow_fallbacks"] = allowFallbacks
        fields["require_parameters"] = requireParameters
        fields["data_collection"] = dataCollection?.rawValue
        fields["zdr"] = zdr
        fields["quantizations"] = quantizations
        if let maxPrice {
            var prices: [String: Any] = [:]
            prices["prompt"] = maxPrice.prompt.map { NSDecimalNumber(decimal: $0) }
            prices["completion"] = maxPrice.completion.map { NSDecimalNumber(decimal: $0) }
            prices["request"] = maxPrice.request.map { NSDecimalNumber(decimal: $0) }
            prices["image"] = maxPrice.image.map { NSDecimalNumber(decimal: $0) }
            fields["max_price"] = prices
        }
        return fields
    }
}

extension Chat {
    /// Reallm's own options, sent as one `reallm` object; nil when none is set. The
    /// rest of the body stays OpenAI's format; the server removes the object before
    /// any provider sees it.
    var reallmOptions: JSONValue? {
        var options: [String: JSONValue] = [:]
        if let provider { options["provider"] = .string(provider) }
        if let retries { options["retries"] = .number(Decimal(retries)) }
        if let effort { options["effort"] = .string(effort.rawValue) }
        if let openRouter, let json = JSONValue(any: openRouter.json) { options["openrouter"] = json }
        return options.isEmpty ? nil : .object(options)
    }
}
