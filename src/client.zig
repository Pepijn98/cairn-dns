//! Public DNS client API.
const core = @import("client/core.zig");

pub const TcpPoolConfig = core.TcpPoolConfig;
pub const Allocator = core.Allocator;
pub const Error = core.Error;
pub const Transport = core.Transport;
pub const Config = core.Config;
pub const Operation = core.Operation;
pub const QueryOptions = core.QueryOptions;
pub const MulticastLimits = core.MulticastLimits;
pub const Client = core.Client;
