using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Titanium.Web.Proxy;
using Titanium.Web.Proxy.Models;

const int MinPasswordLength = 12;

var bindHost = Environment.GetEnvironmentVariable("LISTEN_HOST")?.Trim();
if (string.IsNullOrEmpty(bindHost))
{
    bindHost = "0.0.0.0";
}

if (!IPAddress.TryParse(bindHost, out var bindAddress))
{
    Console.Error.WriteLine($"Error: Invalid LISTEN_HOST '{bindHost}'.");
    return 1;
}

var portRaw = Environment.GetEnvironmentVariable("LISTEN_PORT")?.Trim();
if (string.IsNullOrEmpty(portRaw))
{
    portRaw = "1080";
}

if (!int.TryParse(portRaw, out var port) || port < 1 || port > 65535)
{
    Console.Error.WriteLine($"Error: Invalid LISTEN_PORT '{portRaw}'. Must be 1-65535.");
    return 1;
}

var expectedUser = Environment.GetEnvironmentVariable("PROXY_USER");
var expectedPass = Environment.GetEnvironmentVariable("PROXY_PASS");
if (string.IsNullOrEmpty(expectedUser) || string.IsNullOrEmpty(expectedPass))
{
    Console.Error.WriteLine("Error: PROXY_USER and PROXY_PASS must both be set (refusing to start an open proxy).");
    return 1;
}

if (expectedPass.Length < MinPasswordLength)
{
    Console.Error.WriteLine($"Error: PROXY_PASS must be at least {MinPasswordLength} characters long.");
    return 1;
}

var blockPrivateRaw = Environment.GetEnvironmentVariable("BLOCK_PRIVATE_DESTINATIONS")?.Trim();
var blockPrivate = true;
if (!string.IsNullOrEmpty(blockPrivateRaw) && !bool.TryParse(blockPrivateRaw, out blockPrivate))
{
    Console.Error.WriteLine($"Error: Invalid BLOCK_PRIVATE_DESTINATIONS '{blockPrivateRaw}'. Expected 'true' or 'false'.");
    return 1;
}

// Resource limits: cap concurrent client connections and close clients that never finish the
// SOCKS5 handshake, so idle or slow unauthenticated connections cannot pin slots or memory.
if (!TryReadIntSetting("MAX_CONNECTIONS", 512, 1, 100_000, out var maxConnections) ||
    !TryReadIntSetting("HANDSHAKE_TIMEOUT_SECONDS", 15, 1, 300, out var handshakeTimeoutSeconds))
{
    return 1;
}

// Extra destinations to refuse even when private blocking is on, e.g. this server's own public IP
// (private-range blocking does not cover it, and it reaches other containers' published ports).
var blockedDestinationsRaw = Environment.GetEnvironmentVariable("BLOCKED_DESTINATIONS")?.Trim() ?? string.Empty;
var blockedNetworks = new List<(byte[] Prefix, int Bits)>();
foreach (var entry in blockedDestinationsRaw.Split([',', ' ', ';'], StringSplitOptions.RemoveEmptyEntries))
{
    if (TryParseCidr(entry, out var network))
    {
        blockedNetworks.Add(network);
    }
    else
    {
        Console.Error.WriteLine($"Error: Invalid BLOCKED_DESTINATIONS entry '{entry}'. Expected an IP address or CIDR.");
        return 1;
    }
}

// Pre-hash credentials for constant-time comparison.
var expectedUserHash = SHA256.HashData(Encoding.UTF8.GetBytes(expectedUser));
var expectedPassHash = SHA256.HashData(Encoding.UTF8.GetBytes(expectedPass));

using var proxyServer = new ProxyServer(
    userTrustRootCertificate: false,
    machineTrustRootCertificate: false,
    trustRootCertificateAsAdmin: false)
{
    ReuseSocket = true,
    NoDelay = true,
    BlockPrivateNetworkDestinations = blockPrivate,
    BlockLoopbackDestinations = blockPrivate,
    MaxConcurrentClientConnections = maxConnections
};

// Handshake deadline: armed when a client connects, cancelled once it authenticates.
var pendingHandshakes = new ConcurrentDictionary<IPEndPoint, CancellationTokenSource>();
var handshakeTimeout = TimeSpan.FromSeconds(handshakeTimeoutSeconds);

proxyServer.OnClientConnectionCreate += (_, socket) =>
{
    if (socket.RemoteEndPoint is not IPEndPoint remote)
    {
        return Task.CompletedTask;
    }

    var cts = new CancellationTokenSource();
    pendingHandshakes[remote] = cts;
    _ = Task.Delay(handshakeTimeout, cts.Token).ContinueWith(t =>
    {
        pendingHandshakes.TryRemove(new KeyValuePair<IPEndPoint, CancellationTokenSource>(remote, cts));
        cts.Dispose();
        if (t.IsCanceled)
        {
            return;
        }

        try
        {
            // Unblocks the pending handshake read; the library then closes the connection.
            socket.Shutdown(SocketShutdown.Both);
        }
        catch (ObjectDisposedException)
        {
            // Connection already ended on its own.
        }
        catch (SocketException)
        {
            // Connection already ended on its own.
        }
    }, TaskScheduler.Default);
    return Task.CompletedTask;
};

if (blockedNetworks.Count > 0)
{
    // Runs right after the outbound TCP connect and before any client data is relayed;
    // closing the socket here aborts the tunnel.
    proxyServer.OnServerConnectionCreate += (_, socket) =>
    {
        if (socket.RemoteEndPoint is IPEndPoint destination && IsBlockedDestination(destination.Address))
        {
            Console.Error.WriteLine(
                $"[{DateTimeOffset.UtcNow:O}] Blocked outbound connection to listed destination {destination.Address}");
            socket.Close();
        }

        return Task.CompletedTask;
    };
}

var socksEndPoint = new SocksProxyEndPoint(bindAddress, port, decryptSsl: false)
{
    AuthenticateUserFunc = async args =>
    {
        var userHash = SHA256.HashData(Encoding.UTF8.GetBytes(args.UserName ?? string.Empty));
        var passHash = SHA256.HashData(Encoding.UTF8.GetBytes(args.Password ?? string.Empty));

        var userMatch = CryptographicOperations.FixedTimeEquals(userHash, expectedUserHash);
        var passMatch = CryptographicOperations.FixedTimeEquals(passHash, expectedPassHash);
        if (userMatch && passMatch)
        {
            if (args.ClientRemoteEndPoint is { } client && pendingHandshakes.TryRemove(client, out var deadline))
            {
                deadline.Cancel();
            }

            return true;
        }

        Console.Error.WriteLine(
            $"[{DateTimeOffset.UtcNow:O}] SOCKS5 authentication failed from {args.ClientRemoteEndPoint?.Address?.ToString() ?? "unknown"}");
        await Task.Delay(250);
        return false;
    }
};

proxyServer.AddEndPoint(socksEndPoint);
proxyServer.Start();

Console.WriteLine(
    $"Titanium SOCKS5 proxy listening on {bindAddress}:{port} " +
    $"(RFC 1929 auth enabled, SSL passthrough, block private destinations: {blockPrivate}, " +
    $"blocked destinations: {blockedNetworks.Count}, max connections: {maxConnections}, " +
    $"handshake timeout: {handshakeTimeoutSeconds}s).");

using var shutdown = new ManualResetEventSlim(false);

Console.CancelKeyPress += (_, e) =>
{
    e.Cancel = true;
    shutdown.Set();
};

using var sigTerm = PosixSignalRegistration.Create(PosixSignal.SIGTERM, ctx =>
{
    ctx.Cancel = true;
    shutdown.Set();
});

shutdown.Wait();

Console.WriteLine("Shutting down Titanium SOCKS5 proxy...");
proxyServer.Stop();
return 0;

static IPAddress Normalize(IPAddress address) =>
    address.IsIPv4MappedToIPv6 ? address.MapToIPv4() : address;

bool IsBlockedDestination(IPAddress address)
{
    var bytes = Normalize(address).GetAddressBytes();
    foreach (var (prefix, bits) in blockedNetworks)
    {
        if (prefix.Length == bytes.Length && PrefixMatches(bytes, prefix, bits))
        {
            return true;
        }
    }

    return false;
}

static bool TryParseCidr(string entry, out (byte[] Prefix, int Bits) network)
{
    network = default;
    var slash = entry.IndexOf('/');
    if (!IPAddress.TryParse(slash < 0 ? entry : entry[..slash], out var address))
    {
        return false;
    }

    var bytes = Normalize(address).GetAddressBytes();
    var maxBits = bytes.Length * 8;
    var bits = maxBits;
    if (slash >= 0 && (!int.TryParse(entry[(slash + 1)..], out bits) || bits < 0 || bits > maxBits))
    {
        return false;
    }

    network = (bytes, bits);
    return true;
}

static bool PrefixMatches(byte[] address, byte[] prefix, int bits)
{
    var fullBytes = bits / 8;
    for (var i = 0; i < fullBytes; i++)
    {
        if (address[i] != prefix[i])
        {
            return false;
        }
    }

    var remainder = bits % 8;
    if (remainder == 0)
    {
        return true;
    }

    var mask = (byte)(0xFF << (8 - remainder));
    return (address[fullBytes] & mask) == (prefix[fullBytes] & mask);
}

static bool TryReadIntSetting(string name, int defaultValue, int min, int max, out int value)
{
    var raw = Environment.GetEnvironmentVariable(name)?.Trim();
    if (string.IsNullOrEmpty(raw))
    {
        value = defaultValue;
        return true;
    }

    if (int.TryParse(raw, out value) && value >= min && value <= max)
    {
        return true;
    }

    Console.Error.WriteLine($"Error: Invalid {name} '{raw}'. Must be an integer between {min} and {max}.");
    return false;
}
