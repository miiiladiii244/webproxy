# syntax=docker/dockerfile:1

FROM --platform=$BUILDPLATFORM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src

COPY src/TitaniumSocksProxy.csproj ./
RUN dotnet restore TitaniumSocksProxy.csproj

COPY src/Program.cs ./
RUN dotnet publish TitaniumSocksProxy.csproj \
    -c Release \
    -o /app/publish \
    --no-restore

FROM mcr.microsoft.com/dotnet/runtime:10.0-noble-chiseled AS runtime
WORKDIR /app

COPY --from=build /app/publish ./

ENV LISTEN_HOST=0.0.0.0 \
    LISTEN_PORT=1080 \
    BLOCK_PRIVATE_DESTINATIONS=true \
    DOTNET_EnableDiagnostics=0

EXPOSE 1080/tcp

ENTRYPOINT ["dotnet", "/app/TitaniumSocksProxy.dll"]
