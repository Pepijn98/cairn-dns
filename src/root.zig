pub const protocol = @import("protocol.zig");
pub const srv = @import("srv.zig");
pub const net = @import("net.zig");
pub const client = @import("client.zig");
pub const multicast = @import("multicast.zig");
pub const server = @import("server.zig");

// Top-level re-exports for ergonomic `@import("dns")` usage.
pub const Client = client.Client;
pub const ClientStats = @import("stats.zig").Snapshot;
pub const TcpStats = @import("stats.zig").TcpStats;
pub const TcpConnectMonitor = @import("stats.zig").TcpConnectMonitor;
pub const MulticastClient = multicast.MulticastClient;
pub const Server = server.Server;
pub const Handler = server.Handler;
pub const RequestContext = server.RequestContext;
pub const Transport = server.Transport;
pub const ResolvConf = net.ResolvConf;
pub const MulticastInterface = net.MulticastInterface;

pub const Parsed = protocol.Parsed;
pub const Message = protocol.Message;
pub const Header = protocol.Header;
pub const Options = protocol.Options;
pub const Opcode = protocol.Opcode;
pub const Rcode = protocol.Rcode;
pub const RecordType = protocol.RecordType;
pub const Class = protocol.Class;
pub const Name = protocol.Name;
pub const Question = protocol.Question;
pub const Record = protocol.Record;
pub const Mx = protocol.Mx;
pub const Srv = protocol.Srv;
pub const Soa = protocol.Soa;
pub const Txt = protocol.Txt;
pub const Other = protocol.Other;
pub const FrameDecoder = protocol.FrameDecoder;
pub const ProtocolError = protocol.ProtocolError;
