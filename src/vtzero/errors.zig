//! Errors, grouped like vtzero's exceptions. Every public function returns a
//! subset of `Error`; the geometry decoders also pass on the handler's errors.

const std = @import("std");

/// The data is not a valid vector tile (C++ `format_exception`, and the
/// exceptions protozero throws for invalid protobuf encoding).
pub const FormatError = error{
    /// Field number 0 or above 2^29 - 1.
    InvalidTag,
    /// A field or varint runs past the end of its message.
    UnexpectedEof,
    /// A varint is longer than 10 bytes.
    VarintOverflow,
    /// Wire type 3, 4, 6 or 7.
    UnsupportedWireType,
    InvalidWireType,
    TrailingData,
    /// A varint is too large for the field it is stored in.
    IntegerOverflow,
    InvalidLayerField,
    UnknownLayerField,
    MissingLayerName,
    MissingGeometryField,
    DuplicateGeometryField,
    DuplicateTagsField,
    UnknownGeometryTypeValue,
    UnpairedPropertyIndexes,
    IllegalPropertyValueType,
    MissingTagValue,
};

/// A geometry is malformed while decoding, or would be while building
/// (C++ `geometry_exception`).
pub const GeometryError = error{
    UnknownGeometryType,
    UnexpectedCommand,
    InvalidClosePathCount,
    CountTooLarge,
    TooFewPoints,
    ExpectedMoveToPoint,
    ZeroPointCount,
    AdditionalPointData,
    InvalidLinestringMoveToCount,
    ExpectedLineTo,
    ZeroLineToCount,
    InvalidPolygonMoveToCount,
    ExpectedPolygonLineTo,
    ExpectedClosePath,
    ZeroLengthSegment,
    UnclosedRing,
    InvalidGeometryCount,
    /// Consecutive points are too far apart: deltas must fit in i32.
    CoordinateDeltaTooLarge,
    /// `GeometryFeatureBuilder.setGeometry` got an empty geometry.
    EmptyGeometry,
};

/// A property value was read as the wrong type (C++ `type_exception`).
pub const TypeError = error{WrongPropertyValueType};

/// A layer has a version other than 1 or 2 (C++ `version_exception`).
pub const VersionError = error{UnknownVectorTileVersion};

/// A key or value index is past the end of its table
/// (C++ `out_of_range_exception`).
pub const OutOfRangeError = error{IndexOutOfRange};

/// The API was used in a way vtzero only guards with assertions.
pub const UsageError = error{
    /// Method called on a default-constructed (invalid) object.
    InvalidLayer,
    InvalidFeature,
    InvalidPropertyValue,
    InvalidProperty,
    InvalidIndexValue,
    InvalidIndexPair,
    /// Feature builder methods called in the wrong order.
    InvalidBuilderState,
    IncompleteGeometry,
    GeometryNotSet,
    GeometryAlreadySet,
    /// Feature builder used after `commit` or `rollback`.
    FeatureBuilderFinalized,
    TooManyTableEntries,
    /// The feature's layer has no tables loaded; see `Layer.loadTables`.
    TablesNotLoaded,
    /// `TileBuilder.serializeBounded` or a `vtzero.output` helper was given
    /// too small a buffer.
    BufferTooSmall,
};

pub const Error = FormatError || GeometryError || TypeError || VersionError ||
    OutOfRangeError || UsageError || std.mem.Allocator.Error;
