# zlstack 构建矩阵规范

**版本**: v1.0  
**生效日期**: 2026-06-13

## 1. 三个 CI Profile

zlstack 在 CI 中只构建/测试以下 3 个 profile，禁止添加其他组合：

| Profile | backend | engine | backend-type | 用途 | 测试矩阵 |
|---------|---------|--------|--------------|------|----------|
| **prod** | af_xdp | hybrid (ngtcp2) | zlstack | 生产环境 | 完整集成测试 + 长稳测试 |
| **dev** | tap | hybrid (ngtcp2) | zlstack | 本地开发 + CI 主分支 | 单元测试 + 集成 smoke test |
| **lab** | dpdk | native | zlstack | 实验特性 + 性能测试 | 性能回归 + 新功能实验 |

## 2. 边缘组合（已弃用）

以下组合将在下一个 major 版本移除，CI 不再测试：

- `backend=tap + backend-type=posix` → 用 `dev` profile 替代
- `backend=af_xdp + engine=native` → 性能不足，无生产价值
- `engine=hybrid + backend-type=posix` → 用 `dev` profile 替代
- `engine=hybrid + backend=dpdk` → lab profile

## 3. 收敛效果

**之前**：6 个二进制配置（3 backend × 2 engine） × 2 backend-type = **12 种组合**
**现在**：3 个 CI profile（prod/dev/lab）= **3 种组合**
**降低**：75%

## 4. 构建命令标准

```bash
# dev profile (默认)
zig build

# prod profile
zig build -Dbackend=af_xdp -Denable-zlstack=true

# lab profile
zig build -Dbackend=dpdk -Dengine=native -Denable-zlstack=true
```

## 5. 未来扩展

新增后端或引擎时，必须遵循：
- 新增的功能必须有真实使用场景
- 必须有相应的测试覆盖
- 不能引入新的"边缘组合"

如需添加实验功能，请使用 `lab` profile 而不是新 profile。
