using System.Net;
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
var blockPrivate = string.IsNullOrEmpty(blockPrivateRaw)
    ? true
    : bool.TryParse(blockPrivateRaw, out var parsedBlockPrivate)
        ? parsedBlockPrivate
        : throw new ArgumentException($"Invalid BLOCK_PRIVATE_DESTINATIONS '{blockPrivateRaw}'. Expected 'true' or 'false'.");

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
    BlockLoopbackDestinations = blockPrivate
};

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
    $"(RFC 1929 auth enabled, SSL passthrough, block private destinations: {blockPrivate}).");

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
