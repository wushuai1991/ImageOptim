namespace ImageOptim.Tests;

/// <summary>
/// 校验内嵌的双端契约 <c>shared/toolchain.json</c> 能被读出且结构合理。
/// 与 <c>scripts/check-toolchain.py</c> 分工：脚本检查"契约 ↔ 两端源码"的一致性，
/// 这里保证运行时（内嵌资源、反序列化、必需类型）不会在启动时才炸。
/// </summary>
public sealed class ToolchainContractTests
{
    [Fact]
    public void Contract_IsEmbeddedAndParses()
    {
        var spec = Toolchain.Contract;

        Assert.True(spec.Version > 0);
        Assert.False(string.IsNullOrWhiteSpace(spec.Baseline));
        Assert.NotEmpty(spec.Types);
    }

    [Theory]
    [InlineData("png")]  // 超过 5 种工具，最容易出现遗漏
    [InlineData("jpeg")]
    [InlineData("gif")]
    [InlineData("svg")]
    public void Contract_CoversMainFileTypes(string typeKey)
    {
        Assert.True(Toolchain.Contract.Types.ContainsKey(typeKey), $"contract 缺少类型 {typeKey}");
        Assert.NotEmpty(Toolchain.Contract.Types[typeKey]);
    }

    [Fact]
    public void Contract_ToolIdsAreUniqueWithinType()
    {
        foreach (var (type, tools) in Toolchain.Contract.Types)
        {
            // 同一个 id 允许在不同 JPEG 模式分支各出现一次（如 Best 与单选模式），
            // 因此唯一性按「id + 模式」判定：同一模式下不得重复。
            var keys = tools
                .Select(t => t.Id + "|" + string.Join(",", t.When.Select(c => c.Mode).Where(m => !string.IsNullOrEmpty(m))))
                .ToList();
            Assert.Equal(keys.Count, keys.Distinct(StringComparer.Ordinal).Count());
            Assert.All(tools.Select(t => t.Id), id => Assert.False(string.IsNullOrWhiteSpace(id), $"类型 {type} 里有空工具 id"));
        }
    }

    [Fact]
    public void Contract_ConditionsAreWellFormed()
    {
        foreach (var (type, tools) in Toolchain.Contract.Types)
        {
            foreach (var tool in tools)
            {
                foreach (var c in tool.When.Concat(tool.Unless))
                {
                    var hasDiscriminator = !string.IsNullOrEmpty(c.Pref)
                        || !string.IsNullOrEmpty(c.Flag)
                        || !string.IsNullOrEmpty(c.Mode);
                    Assert.True(hasDiscriminator, $"{type}/{tool.Id} 有条件既没有 pref/flag 也没有 mode");

                    var isNumeric = c.Gt.HasValue || c.Lt.HasValue || c.Gte.HasValue || c.Lte.HasValue;
                    if (isNumeric)
                    {
                        Assert.False(string.IsNullOrEmpty(c.Pref), $"{type}/{tool.Id} 的数值条件没有 pref");
                    }
                }
            }
        }
    }

    [Fact]
    public void Contract_PlatformValuesAreKnown()
    {
        var known = new[] { "windows", "macos" };
        foreach (var (type, tools) in Toolchain.Contract.Types)
        {
            foreach (var tool in tools)
            {
                if (tool.Platforms == null)
                    continue;
                Assert.NotEmpty(tool.Platforms);
                Assert.All(tool.Platforms, p => Assert.Contains(p, known));
            }
        }
    }

    [Fact]
    public void Contract_SvgoIsMacOsOnly()
    {
        // svgo 在 Windows 侧整体移除了（无可用二进制）。若有人把它改回双平台，
        // 这条会失败——提醒同时恢复 Windows 的下载段/偏好项/Worker。
        var svgo = Toolchain.Contract.Types["svg"].Single(t => t.Id == "svgo");

        Assert.NotNull(svgo.Platforms);
        Assert.Contains("macos", svgo.Platforms!);
        Assert.DoesNotContain("windows", svgo.Platforms!);
    }

    [Fact]
    public void Contract_UnknownFlagsAreNotUsed()
    {
        // 目前只实现了 lossyConverted 一个状态位；契约里出现别的说明实现漏了
        foreach (var (type, tools) in Toolchain.Contract.Types)
        {
            foreach (var tool in tools)
            {
                foreach (var flag in tool.SetFlags)
                {
                    Assert.True(flag == "lossyConverted", $"{type}/{tool.Id} 使用了未实现的状态位 {flag}");
                }
            }
        }
    }
}
