# syntax=docker/dockerfile:1

# ---- build: restore + publish the API ----
FROM mcr.microsoft.com/dotnet/sdk:10.0-alpine AS build
WORKDIR /src

# Copy only the .csproj files first so the restore layer is cached
COPY FcTradeManager.API/*.csproj            FcTradeManager.API/
COPY FcTradeManager.Application/*.csproj    FcTradeManager.Application/
COPY FcTradeManager.Domain/*.csproj         FcTradeManager.Domain/
COPY FcTradeManager.Infrastructure/*.csproj FcTradeManager.Infrastructure/
RUN dotnet restore FcTradeManager.API/FcTradeManager.API.csproj

COPY FcTradeManager.API/            FcTradeManager.API/
COPY FcTradeManager.Application/    FcTradeManager.Application/
COPY FcTradeManager.Domain/         FcTradeManager.Domain/
COPY FcTradeManager.Infrastructure/ FcTradeManager.Infrastructure/
RUN dotnet publish FcTradeManager.API/FcTradeManager.API.csproj -c Release -o /app/publish --no-restore

# ---- migrate: one-off job that applies the EF Core migrations ----
# Use: docker compose runs it before the API (service "migrate").
FROM build AS migrate
RUN dotnet tool install --global dotnet-ef --version "10.*"
ENV PATH="$PATH:/root/.dotnet/tools"
RUN dotnet build FcTradeManager.API/FcTradeManager.API.csproj -c Release --no-restore
# The connection string and JwtSettings__Secret come from environment variables
# (EF loads Program.cs to build the DbContext, so the API's required settings must exist).
CMD ["sh", "-c", "dotnet ef database update --project FcTradeManager.Infrastructure --startup-project FcTradeManager.API --configuration Release --no-build --connection \"$ConnectionStrings__DefaultConnection\""]

# ---- runtime (last stage = default target) ----
FROM mcr.microsoft.com/dotnet/aspnet:10.0-alpine AS runtime
WORKDIR /app
ENV ASPNETCORE_URLS=http://+:8080
COPY --from=build /app/publish .
USER $APP_UID
EXPOSE 8080
ENTRYPOINT ["dotnet", "FcTradeManager.API.dll"]
