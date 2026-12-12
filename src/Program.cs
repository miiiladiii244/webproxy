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

// Proxy types: SOCKS5 (default on) and HTTP (default off), sharing one login and all limits.
// Internal listen ports are deliberately unusual: Titanium's self-loop guard does a blocking
// reverse-DNS lookup for every outbound connection whose destination port equals one of its
// listening ports, which stalls requests to common ports such as 1080 or 8080.
if (!TryReadBoolSetting("SOCKS_ENABLED", true, out var socksEnabled) ||
    !TryReadBoolSetting("HTTP_ENABLED", false, out var httpEnabled) ||
    !TryReadIntSetting("LISTEN_PORT", 61080, 1, 65535, out var socksPort) ||
    !TryReadIntSetting("HTTP_LISTEN_PORT", 61081, 1, 65535, out var httpPort))
{
    return 1;
}

if (!socksEnabled && !httpEnabled)
{
    Console.Error.WriteLine("Error: Both SOCKS_ENABLED and HTTP_ENABLED are false; nothing to serve.");
    return 1;
}

if (socksEnabled && httpEnabled && socksPort == httpPort)
{
    Console.Error.WriteLine($"Error: LISTEN_PORT and HTTP_LISTEN_PORT must differ (both are {socksPort}).");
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

if (!TryReadBoolSetting("BLOCK_PRIVATE_DESTINATIONS", true, out var blockPrivate))
{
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

async Task<bool> AuthenticateAsync(string? userName, string? password, IPEndPoint? client, string protocol)
{
    var userHash = SHA256.HashData(Encoding.UTF8.GetBytes(userName ?? string.Empty));
    var passHash = SHA256.HashData(Encoding.UTF8.GetBytes(password ?? string.Empty));

    var userMatch = CryptographicOperations.FixedTimeEquals(userHash, expectedUserHash);
    var passMatch = CryptographicOperations.FixedTimeEquals(passHash, expectedPassHash);
    if (userMatch && passMatch)
    {
        if (client is not null && pendingHandshakes.TryRemove(client, out var deadline))
        {
            deadline.Cancel();
        }

        return true;
    }

    Console.Error.WriteLine(
        $"[{DateTimeOffset.UtcNow:O}] {protocol} authentication failed from {client?.Address?.ToString() ?? "unknown"}");
    await Task.Delay(250);
    return false;
}

if (socksEnabled)
{
    proxyServer.AddEndPoint(new SocksProxyEndPoint(bindAddress, socksPort, decryptSsl: false)
    {
        AuthenticateUserFunc = args => AuthenticateAsync(args.UserName, args.Password, args.ClientRemoteEndPoint, "SOCKS5")
    });
}

if (httpEnabled)
{
    // Basic auth on every request and CONNECT; HTTPS is tunnelled without decryption.
    proxyServer.ProxyBasicAuthenticateFunc = (session, userName, password) =>
        AuthenticateAsync(userName, password, session?.ClientRemoteEndPoint, "HTTP proxy");
    proxyServer.AddEndPoint(new ExplicitProxyEndPoint(bindAddress, httpPort, decryptSsl: false));
}

proxyServer.Start();

Console.WriteLine(
    $"Titanium proxy listening (SOCKS5: {(socksEnabled ? $"{bindAddress}:{socksPort}" : "disabled")}, " +
    $"HTTP: {(httpEnabled ? $"{bindAddress}:{httpPort}" : "disabled")}; " +
    $"auth required, TLS passthrough, block private destinations: {blockPrivate}, " +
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

static bool TryReadBoolSetting(string name, bool defaultValue, out bool value)
{
    var raw = Environment.GetEnvironmentVariable(name)?.Trim();
    if (string.IsNullOrEmpty(raw))
    {
        value = defaultValue;
        return true;
    }

    if (bool.TryParse(raw, out value))
    {
        return true;
    }

    Console.Error.WriteLine($"Error: Invalid {name} '{raw}'. Expected 'true' or 'false'.");
    return false;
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
