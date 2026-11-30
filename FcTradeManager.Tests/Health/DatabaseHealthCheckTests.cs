using FcTradeManager.API.Health;
using FcTradeManager.Tests.Support;
using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace FcTradeManager.Tests.Health;

// RNF11: /health/ready depends on this check
public class DatabaseHealthCheckTests
{
    [Fact]
    public async Task Is_healthy_when_the_database_is_reachable()
    {
        using var db = new TestDb();

        var result = await new DatabaseHealthCheck(db.Context).CheckHealthAsync(new HealthCheckContext());

        Assert.Equal(HealthStatus.Healthy, result.Status);
    }

    [Fact]
    public async Task Is_unhealthy_when_the_database_cannot_be_reached()
    {
        var db = new TestDb();
        var context = db.Context;
        db.Dispose(); // closes the connection and disposes the context

        var result = await new DatabaseHealthCheck(context).CheckHealthAsync(new HealthCheckContext());

        Assert.Equal(HealthStatus.Unhealthy, result.Status);
    }
}
