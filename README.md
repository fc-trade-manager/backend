# FC Trade Manager — Backend

**English** | [Português (BR)](README.pt-BR.md)

![.NET](https://img.shields.io/badge/.NET-10.0-512BD4?logo=dotnet&logoColor=white)
![ASP.NET Core](https://img.shields.io/badge/ASP.NET%20Core-Web%20API-512BD4?logo=dotnet&logoColor=white)
![EF Core](https://img.shields.io/badge/EF%20Core-10.0-512BD4)
[![CI](https://github.com/fc-trade-manager/backend/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/fc-trade-manager/backend/actions/workflows/ci.yml)

REST API to track **EA SPORTS FC Ultimate Team** cards as a trading portfolio: keep a watchlist with target prices, store a price history, register buys and sells with the profit calculated **after the market fee**, and get **alerts** when a price reaches a target.

This is a portfolio project. The React front-end lives in a separate repository: [fc-trade-manager/frontend](https://github.com/fc-trade-manager/frontend).

> **Unofficial fan project.** It is not affiliated with, endorsed by or connected to Electronic Arts. The card catalog (`Data/cards.csv`) is **illustrative** and all simulated prices are fictional.

---

## Table of contents

- [Overview](#overview)
- [Main business decisions](#main-business-decisions)
- [Business rules](#business-rules)
- [Architecture](#architecture)
- [Database](#database)
- [API](#api)
- [Getting started](#getting-started)
- [Demo data (prices)](#demo-data-prices)
- [Testing and CI](#testing-and-ci)
- [Known limitations and roadmap](#known-limitations-and-roadmap)
- [Credits](#credits)

---

## Overview

| Module | What it does |
| --- | --- |
| Authentication | Register (e-mail, username, display name, password) and login; short-lived JWT access token plus rotating refresh token |
| Catalog | Cards loaded from a CSV, public search with filters and pagination |
| Prices | Price snapshots per card (`manual` or `simulated`) with 24h / 7d / 30d history; the simulated history is kept up to date hourly while the API runs |
| Watchlist | Cards with buy/sell targets, last price, 24h change and distance to each target |
| Trades | Buys and sells with profit calculated after the 5% fee; edit and delete with consistency checks |
| Dashboard | Total profit, best and worst sale, open positions |
| Alerts | A background service creates an alert when a target is reached |

![Swagger overview](docs/img/swagger-overview.png)

## Main business decisions

The reasoning behind the rules (the rules themselves are listed in [Business rules](#business-rules)).

### 1. No external price source; prices are snapshots

There is no public API for Ultimate Team market prices, and EA's rules discourage third-party apps that access the game's servers. Scraping is fragile and may violate terms. So the system does not depend on an external source: every price is stored as an immutable **snapshot** (`Price`, `RecordedAt`, `Source`).

- `manual`: registered by a user through `POST /api/cards/{cardId}/prices`.
- `simulated`: fictional prices for development and demos. The first 30 days are created by a separate script (see [Demo data](#demo-data-prices)) and then continued by the API itself (see decision 9). The column exists so simulated data can be told apart and replaced without ever touching manual prices.
- The "current price" of a card is always its **latest snapshot**, however old it is.

### 2. Profit follows the game's economy: 5% fee and average cost

Selling on the market costs 5% of the sale price, so a trade is only a gain if the net amount beats what was paid. Profit is calculated only for **sells**, using the **average buy price** of the buys made up to that moment (simple and predictable for a portfolio demo; FIFO or lot tracking was deliberately left out). A buy has `calculatedProfit = 0`. The dashboard sums only sells.

Worked example: buy 2 at 1,000 and 1 at 1,300 (average 1,100); sell 1 at 2,000 → net 1,900 → profit **800**.

### 3. A position can never be negative, at any point in time

You cannot sell what you do not have. Besides checking the present, the API checks the **whole timeline** of the card (buys first when timestamps tie). This matters because trades can be **edited or deleted**: deleting an old buy, or changing a sell's quantity, could make a later sell impossible. Every create/update/delete is simulated in memory and **validated before anything is saved**; if it breaks the timeline the API answers `400`.

The trade date (`executedAt`) is set by the server and is not editable, which keeps the timeline trustworthy.

### 4. Watchlist: one entry per card, targets must make sense

A card appears once per user (unique `(UserId, CardId)`; duplicate → `409`) and the buy target must be **lower** than the sell target. Targets and prices use the same range (200 to 15,000,000), which is the allowed price range of the game's market as modeled here (different rarities operate on different brackets, but this logic isn't considered on this demo for simplicty reasons).

### 5. Alerts fire once per crossing, not once per cycle

A background service evaluates every watchlist item periodically (every 60 seconds by default, configurable via `PriceAlert:CheckIntervalSeconds`) against the latest price. Naively, an alert would be created on every cycle while the price stays below the target. Instead each item remembers whether each side is **currently triggered**:

- Buy side fires when `price <= targetBuyPrice`; sell side fires when `price >= targetSellPrice`.
- It fires **only when the condition becomes true** (flag off → on). While it stays true, nothing new is created.
- When the price **comes back** across the target, the flag is cleared (re-armed) and a later crossing fires again.
- **Editing a target resets its flag**, so a new target can fire immediately if the price already satisfies it.
- The decision is a pure function (`Domain/Rules/AlertRules.cs`), so it is easy to unit test.

```mermaid
flowchart LR
    A["Price registered<br/>POST /api/cards/{id}/prices"] --> B[("PriceSnapshots")]
    S["PriceSimulationBackgroundService<br/>one price per card every full hour"] --> B
    C["PriceAlertBackgroundService<br/>every 60s by default"] -->|"latest price per watched card"| B
    C --> D{"AlertRules.Evaluate"}
    D -->|"condition true and flag off"| E["Create Alert<br/>flag = on"]
    D -->|"condition false"| F["flag = off (re-armed)"]
    E --> G["GET /api/alerts"]
```

### 6. 24-hour change uses a fair baseline

The watchlist shows how much the price moved in 24h, in coins and percent. The baseline is the latest snapshot **from 24h ago or older**; if there is none but the last 24h has at least two snapshots, the oldest of the window is used; otherwise the change is `null` (not enough data, rather than a misleading `0`).

### 7. Authentication: short access token, rotating refresh token

- Access token (JWT, HS256): 15 minutes (60 in Development), zero clock skew.
- Refresh token: random 64 bytes, **only its SHA-256 hash is stored**; valid 7 days; **rotated** on every refresh (the old one is revoked and linked to the new one).
- **Reuse detection**: presenting an already-revoked refresh token is treated as theft and revokes **all** active tokens of that user.
- Passwords use BCrypt. E-mail and username are normalized to lowercase and are unique. Login is by **e-mail**.
- The JWT secret (≥ 32 bytes) and the connection string are required at startup (the app refuses to start without them) and are never kept in the repository.

### 8. Catalog: public, paged and seeded from a CSV

`GET /api/cards` is public (anyone can browse), paged (default 20, max 100) and ordered by name. The catalog is imported from `Data/cards.csv` **only when the `Cards` table is empty**, so restarts never duplicate or overwrite cards. Each card has an `ExternalRef` (e.g. `cards-030`): a **stable identifier that lives in the CSV**. The card `Id` (GUID) is generated on import and therefore differs in every database, so `ExternalRef` is what lets external tools, like the price script, refer to a card across databases.

### 9. Live price simulation behind `IPriceProvider`

Automatic prices come from a source hidden behind the `IPriceProvider` interface (RF15). Today the only implementation is `SimulatedPriceProvider`; a legitimate external source would be a new implementation, without changing the rest of the system.

- The seed script creates the first 30 days (one price per hour). The `PriceSimulationBackgroundService` **continues** that history: on startup it fills every hour between each card's last simulated price and the current hour (at most 30 days), and then creates one new price per card every full hour (UTC) while the API is running.
- It continues from the data, not from a formula. The "normal level" of a card is the average of its last 7 days of simulated prices (without the Friday rise); the next price is that level, plus the Friday rise, plus a small noise that remembers the previous hour. So the first new price stays close to the last one, and a price pinned with the script's `end` option stays coherent.
- The same card and hour always give the same price (no hidden random state), so generating an hour twice can never create two different values.
- **RN10, manual prevails.** The service never creates a simulated price in a minute that already has a manual one, and the price history hides a simulated price when a manual one exists at the same minute.
- Cards with no simulated history yet are skipped: the script is still the way to create the initial history.
- The current price is the latest snapshot of any source, so a manual price is the current price only until the next simulated hour.
- The model is a pure function (`Domain/Rules/PriceSimulationRules.cs`), like the alert rules. It can be switched off with `PriceSimulation:Enabled` (see [Getting started](#getting-started)).

### 10. Technical decisions worth knowing

- **Enums are stored as lowercase text** in the database (`buy`, `sell`, `manual`, `simulated`) and exposed as **camelCase strings** in JSON, never as numbers: readable data and a clear API contract.
- **Layered solution** (Domain ← Application ← Infrastructure ← API): rules live in the domain/services, controllers only translate HTTP.
- **Migrations are applied by the developer** (`dotnet ef database update`), not automatically at startup, to avoid surprise schema changes.
- **Swagger is enabled only in Development.** CORS origins come from configuration.

## Business rules

| Rule | Description |
| --- | --- |
| RN01 | Net value of a sale = sell price × 0.95 (the market keeps 5%). |
| RN02 | Profit of a sale = (net sell price − average buy price) × quantity. The average considers all buys of that card up to the time of the sale. |
| RN03 | Total profit = sum of the profit of all sales (buys count as zero). |
| RN04 | The open position of a card can never be negative at any point in time; validated chronologically on create, edit and delete of trades. |
| RN05 | 24h change compares the last price with a baseline (see decision 6) and is returned in coins and percent. |
| RN06 | Buy alert when `price <= targetBuyPrice`; sell alert when `price >= targetSellPrice`. |
| RN07 | An alert fires once per crossing; it is re-armed when the price comes back or when the user changes the target. |
| RN08 | Prices are between 200 and 15,000,000 coins; trade quantity between 1 and 100. |
| RN09 | A card appears once per watchlist and the buy target must be lower than the sell target. |
| RN10 | A manual price prevails over a simulated one at the same minute (see decision 9). |

## Architecture

Dependencies point inward: the domain knows nothing about the other layers.

```mermaid
flowchart LR
    Client["Client<br/>(React app, Swagger, .http)"] -->|"HTTPS + JWT"| API

    subgraph Solution["FcTradeManager.slnx"]
        API["FcTradeManager.API<br/>Controllers, Program.cs"]
        App["FcTradeManager.Application<br/>DTOs, service interfaces"]
        Infra["FcTradeManager.Infrastructure<br/>Services, EF Core, background service"]
        Domain["FcTradeManager.Domain<br/>Entities, enums, pure rules"]
        Tests["FcTradeManager.Tests<br/>xUnit"]

        API --> App
        API --> Infra
        Infra --> App
        Infra --> Domain
        App --> Domain
        Tests -.-> API
        Tests -.-> Infra
    end

    Infra --> DB[("PostgreSQL")]
```

```
FcTradeManager.slnx
├── FcTradeManager.API/              Controllers, Program.cs, appsettings, Data/cards.csv, .http file
├── FcTradeManager.Application/      DTOs and service interfaces (including IPriceProvider)
├── FcTradeManager.Domain/           Entities, enums and pure rules (Rules/AlertRules.cs, Rules/PriceSimulationRules.cs)
├── FcTradeManager.Infrastructure/   AppDbContext, migrations, services, SimulatedPriceProvider, BackgroundServices/
└── FcTradeManager.Tests/            xUnit unit tests (rules, services, DTOs, database constraints, background services)
```

| Area | Technology |
| --- | --- |
| Runtime | C# on .NET 10 |
| Web | ASP.NET Core Web API, Swashbuckle (Swagger) |
| Data | EF Core 10 + Npgsql, PostgreSQL |
| Auth | JWT Bearer, BCrypt.Net-Next |
| Background work | `BackgroundService` (price alerts, live price simulation) |
| Tests | xUnit, NSubstitute, EF Core SQLite in-memory |

## Database

PostgreSQL, managed with EF Core migrations. Money values are integers (in-game coins). Enum columns hold lowercase text.

```mermaid
erDiagram
    Users ||--o{ WatchlistItems : "watches"
    Users ||--o{ Trades : "executes"
    Users ||--o{ Alerts : "receives"
    Users ||--o{ RefreshTokens : "owns"
    Cards ||--o{ WatchlistItems : "is watched in"
    Cards ||--o{ PriceSnapshots : "has price history"
    Cards ||--o{ Trades : "is traded in"
    Cards ||--o{ Alerts : "triggers"

    Users {
        uuid Id PK
        string Email UK
        string Username UK "max 20, lowercase"
        string DisplayName "max 40"
        string PasswordHash "BCrypt"
        datetime CreatedAt
    }
    Cards {
        uuid Id PK
        string Name "required, max 150"
        int Overall
        string Position
        string Club
        string Rarity
        string ExternalRef "stable key from the CSV"
    }
    WatchlistItems {
        uuid Id PK
        uuid UserId FK
        uuid CardId FK
        int BuyTarget
        int SellTarget
        boolean BuyAlertTriggered
        boolean SellAlertTriggered
        datetime CreatedAt
    }
    PriceSnapshots {
        uuid Id PK
        uuid CardId FK
        int Price
        string Source "manual or simulated"
        datetime RecordedAt
    }
    Trades {
        uuid Id PK
        uuid UserId FK
        uuid CardId FK
        string Type "buy or sell"
        int Price
        int Quantity
        datetime ExecutedAt
    }
    Alerts {
        uuid Id PK
        uuid UserId FK
        uuid CardId FK
        string Kind "buy or sell"
        int TriggeredPrice
        datetime CreatedAt
        datetime ReadAt "null = unread"
    }
    RefreshTokens {
        uuid Id PK
        uuid UserId FK
        string TokenHash UK "SHA-256, never the raw token"
        datetime CreatedAt
        datetime ExpiresAt
        datetime RevokedAt "null = active"
        string ReplacedByTokenHash "rotation chain"
    }
```

| Table | Constraint or index | Purpose |
| --- | --- | --- |
| `Users` | Unique `Email`; unique `Username` | No duplicate accounts |
| `WatchlistItems` | Unique `(UserId, CardId)` | A card appears once per watchlist |
| `PriceSnapshots` | Index `(CardId, RecordedAt)` | Fast history and latest-price queries |
| `RefreshTokens` | Unique `TokenHash` | Lookup by hash; rotation and reuse detection |
| `Cards` | `Name` required, max 150 | Catalog integrity |

## API

Interactive docs at `/swagger` in the Development environment. JSON enums are camelCase strings (`"buy"`, `"sell"`, `"manual"`, `"simulated"`). Business errors return `{ "message": "..." }`; validation errors return the standard ASP.NET problem details (`400`).

### Endpoints

| Method | Route | Auth | Description |
| --- | --- | --- | --- |
| POST | `/api/auth/register` | No | Create an account; returns tokens |
| POST | `/api/auth/login` | No | Log in with e-mail and password |
| POST | `/api/auth/refresh` | No | Exchange a refresh token for a new pair |
| POST | `/api/auth/logout` | No | Revoke a refresh token (`204`) |
| GET | `/api/cards` | No | Search the catalog, paged |
| GET | `/api/cards/{id}` | Yes | One card |
| GET | `/api/cards/{cardId}/prices?period=24h` | Yes | Price history (`24h`, `7d`, `30d`); a manual price hides a simulated one at the same minute (RN10) |
| POST | `/api/cards/{cardId}/prices` | Yes | Register a manual price |
| GET | `/api/watchlist?sortBy=name` | Yes | Watchlist with prices and variation (`name`, `price`, `change`) |
| POST | `/api/watchlist` | Yes | Add a card with targets |
| PUT | `/api/watchlist/{id}` | Yes | Change the targets (`{id}` is the watchlist item id) |
| DELETE | `/api/watchlist/{id}` | Yes | Remove from the watchlist (`204`) |
| GET | `/api/trades` | Yes | List trades with calculated profit, newest first |
| POST | `/api/trades` | Yes | Register a buy or sell |
| PUT | `/api/trades/{id}` | Yes | Edit a trade |
| DELETE | `/api/trades/{id}` | Yes | Delete a trade (`204`) |
| GET | `/api/dashboard` | Yes | Profit summary and open positions |
| GET | `/api/alerts` | Yes | List alerts, newest first |
| POST | `/api/alerts/{id}/read` | Yes | Mark an alert as read (`204`) |
| GET | `/health` | No | Liveness probe; returns 200 Healthy when the API is up |
| GET | `/health/ready` | No | Readiness probe; checks the database connection (200 Healthy or 503 Unhealthy) |

`GET /api/cards` query parameters: `name` (contains), `overall` (minimum), `position`, `rarity`, `page` (default 1), `pageSize` (default 20, 1–100).

![Swagger auth](docs/img/swagger-auth.png)

### Request bodies

| Endpoint | Body | Validation |
| --- | --- | --- |
| `POST /api/auth/register` | `{ "email", "password", "username", "displayName" }` | valid e-mail; password ≥ 8; username `[A-Za-z0-9_]`, 3–18; displayName 3–25 |
| `POST /api/auth/login` | `{ "email", "password" }` | required |
| `POST /api/auth/refresh` / `logout` | `{ "refreshToken" }` | required |
| `POST /api/cards/{cardId}/prices` | `{ "price" }` | 200–15,000,000 |
| `POST /api/watchlist` | `{ "cardId", "targetBuyPrice", "targetSellPrice" }` | both 200–15,000,000; buy < sell |
| `PUT /api/watchlist/{id}` | `{ "targetBuyPrice", "targetSellPrice" }` | both 200–15,000,000; buy < sell |
| `POST` / `PUT /api/trades` | `{ "cardId", "type", "price", "quantity" }` | price 200–15,000,000; quantity 1–100; `type` is `buy` or `sell` |

> The create body, the update body and the response of the watchlist all use `targetBuyPrice` and `targetSellPrice`.

### Responses (main shapes)

```jsonc
// auth (register / login / refresh)
{ "userId": "…", "email": "…", "username": "…", "displayName": "…",
  "token": "<JWT>", "refreshToken": "<opaque>", "expiresAt": "2026-11-13T14:00:00Z" }

// GET /api/cards
{ "items": [ { "id": "…", "name": "…", "overall": 91, "position": "ST",
               "club": "…", "rarity": "…", "externalRef": "cards-030" } ],
  "page": 1, "pageSize": 20, "totalItems": 156, "totalPages": 8 }

// GET /api/watchlist (item)
{ "id": "…", "cardId": "…", "cardName": "…", "overall": 91, "position": "ST",
  "club": "…", "rarity": "…", "targetBuyPrice": 55000, "targetSellPrice": 70000,
  "createdAt": "…", "lastPrice": 54000, "priceChange24h": -1500,
  "priceChangePercent24h": -2.7, "distanceToBuy": -1000, "distanceToSell": 16000 }

// GET /api/trades (item)
{ "id": "…", "cardId": "…", "cardName": "…", "type": "sell", "price": 2000,
  "quantity": 1, "calculatedProfit": 800.00, "executedAt": "…" }

// GET /api/dashboard
{ "totalProfit": 800.00, "bestTradeProfit": 800.00, "worstTradeProfit": 800.00,
  "openPositionsCount": 1, "openPositions": [ { "cardId": "…", "cardName": "…", "quantity": 2 } ] }

// GET /api/alerts (item)
{ "id": "…", "cardId": "…", "cardName": "…", "kind": "buy",
  "triggeredPrice": 54000, "createdAt": "…", "readAt": null }
```

`distanceToBuy` = last price − buy target (negative means already below the target); `distanceToSell` = sell target − last price.

## Getting started

### Prerequisites

- [.NET 10 SDK](https://dotnet.microsoft.com/download)
- PostgreSQL (local install or Docker, I reccomend Docker)
- EF Core CLI: `dotnet tool install --global dotnet-ef`

### 1. Clone

```bash
git clone https://github.com/fc-trade-manager/backend.git
cd backend
```

### 2. Configure secrets

The connection string and the JWT secret are **not** in the repository (the app will not start without them). Use .NET user secrets:

```bash
cd FcTradeManager.API
dotnet user-secrets set "ConnectionStrings:DefaultConnection" "Host=localhost;Database=fctrademanager;Username=postgres;Password=YOUR_PASSWORD"
dotnet user-secrets set "JwtSettings:Secret" "a-long-random-string-with-at-least-32-characters"
cd ..
```

In production use environment variables instead: `ConnectionStrings__DefaultConnection`, `JwtSettings__Secret`, `Cors__AllowedOrigins__0`.

| Setting | Default | Notes |
| --- | --- | --- |
| `JwtSettings:Issuer` / `Audience` | `FcTradeManager` / `FcTradeManagerClients` | |
| `JwtSettings:AccessTokenMinutes` | 15 (60 in Development) | |
| `JwtSettings:RefreshTokenDays` | 7 | |
| `PriceSimulation:Enabled` | `true` | Turns the live price generation off (the seed script and manual prices keep working) |
| `PriceSimulation:FridayBoost` | `true` | Friday rise (+8%, falling until Monday) for cards with overall ≥ 86, as in the seed script |
| `PriceAlert:CheckIntervalSeconds` | `60` | Interval in seconds between alert evaluation cycles (can be lowered for E2E/API tests) |
| `Cors:AllowedOrigins` | `[]` (Development: `localhost:3000`, `localhost:5173`) | Add your front-end origin; in production an empty list logs a warning and browsers are blocked |

### 3. Create the database

```bash
dotnet ef database update --project FcTradeManager.Infrastructure --startup-project FcTradeManager.API
```

### 4. Run

```bash
cd FcTradeManager.API
dotnet run
```

Listens on `http://localhost:5041` (the `https` profile also uses `https://localhost:7185`). Swagger: `http://localhost:5041/swagger`.

On startup the catalog is imported from `Data/cards.csv` (copied to the build output) **only if `Cards` is empty**. Rows with fewer than 6 columns are skipped; the parser splits on `,`, so card names cannot contain commas.

### 5. Try it

`FcTradeManager.API/FcTradeManager.API.http` has ready-made requests. With `curl`:

```bash
# register (the response includes the tokens)
curl -X POST http://localhost:5041/api/auth/register -H "Content-Type: application/json" \
  -d '{"email":"me@example.com","password":"MyPassw0rd!","username":"me_trader","displayName":"Me Trader"}'

# find a card
curl "http://localhost:5041/api/cards?name=mbapp"

# add it to the watchlist
curl -X POST http://localhost:5041/api/watchlist -H "Authorization: Bearer <TOKEN>" -H "Content-Type: application/json" \
  -d '{"cardId":"<CARD_ID>","targetBuyPrice":1000,"targetSellPrice":2000}'

# register a manual price below the buy target
curl -X POST http://localhost:5041/api/cards/<CARD_ID>/prices -H "Authorization: Bearer <TOKEN>" -H "Content-Type: application/json" \
  -d '{"price":900}'
```

Within about a minute, `GET /api/alerts` shows a `buy` alert.

## Demo data (prices)

To have 30 days of charts from day one, a separate script generates simulated history: **`seed_prices.py`** (single file, no dependencies). It reads `cards.csv`, joins cards by `ExternalRef` and writes a `.sql` file that inserts snapshots with `Source = 'simulated'` (re-running replaces only simulated rows; manual prices are never touched).

For more info on how the script works, check its [repository](https://github.com/fc-trade-manager/price-seed-script). The script doesn't generate realistic prices, but instead populates the DB for the demos sake.

The script is for the **initial** history. After it runs, the API keeps that history current by itself: when it starts, the missing hours are created automatically, and then a new price per card every full hour (see decision 9). Running the script again replaces all simulated rows (manual prices are never touched), so use it for the first load or to start over.

![Price history](docs/img/price-history.png)

## Testing and CI

Unit tests live in `FcTradeManager.Tests` (xUnit, NSubstitute, EF Core SQLite in-memory). Every test gets its own in-memory database, so **no PostgreSQL is needed** to run them.

| Folder | What it covers |
| --- | --- |
| `Rules/` | Pure rules: `AlertRules` (RN06, RN07) and `PriceSimulationRules` (hourly slots, Friday rise, rounding, state read from the history) |
| `Services/` | Auth, trades and profit calculation, watchlist, prices (including RN10 on the history), alerts, card seeding, `SimulatedPriceProvider` |
| `BackgroundServices/` | `PriceAlertBackgroundService` (one cycle at a time) and `PriceSimulationBackgroundService` (gap filling, no duplicates, 30-day limit, RN10) |
| `Data/` | Database constraints (unique indexes, required fields) |
| `Dtos/` | Validation attributes (RN08 ranges, username and display name) |

API (Postman), end-to-end (Playwright) and performance (k6) suites are planned as separate repositories; see the [organization page](https://github.com/fc-trade-manager).

```bash
dotnet test
```

GitHub Actions (`.github/workflows/ci.yml`) restores, builds and tests on every push to `main` and on pull requests.

## Known limitations and roadmap

- **Prices are global** and any authenticated user can register them (acceptable for personal/demo use), but in future releases only the admin will be able to alter prices.
- Migrations are not applied automatically; there is no Docker Compose yet (planned).
- No rate limiting; expired/revoked refresh tokens are never purged.
- The CSV parser is minimal (comma split, no quoting).
- Alerts compare against the latest snapshot regardless of its age.
- Simulated prices are generated for every card that has simulated history, not only watchlist cards.
- The seed script's per-card `noise` and `boost` options are not known to the live generator; use `PriceSimulation:FridayBoost` to turn the Friday rise off for every card.
- Not implemented: change password / delete account, e-mail or real-time notifications, CSV export.

Roadmap: Docker Compose, API tests with Postman, end-to-end (Playwright) and performance (k6) suites in separate repositories, public deployment.

## Credits

Author: [Mysterion147](https://github.com/Mysterion147) · License: [MIT](LICENSE)

The base of this documentation was generated by [Claude](https://claude.ai) (Anthropic) from the repository and the project requirements, and reviewed manually by the author.