<p align="center">
  <img src="ios/Local/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="108" alt="知更鸟图标">
</p>

# 知更鸟 · notifybird 1.2.14

iPhone 上的私人通知收件箱。按应用和发送者分组，支持搜索、特别关注和每日简报。收集与阅读在本机完成，无需账号或 AI 模型。

[图文指南](docs/iPhone.md) · [Android 计划](docs/Android.md) · [路线图](ROADMAP.md) · [事件格式](shared/local-v1/README.md)

## 开始使用

1. 打开知更鸟，添加[「知更鸟-聆听」快捷指令](https://www.icloud.com/shortcuts/5f3424a05c90479bb994a03b237719f1)。设备须支持「收到通知」触发器。
2. 点「App」选择应用，打开「自动化」。新指令已指定本机的 `notify-bird-inbox` 目录。
3. 回到知更鸟，点「授权文件访问」。若提示输出 1 个文本项目，点「允许一次」。首次试写通过后，向导会短暂显示「配置成功」，再自动进入「分组」。

**隐私**：快捷指令暂存文件为明文，入库后正文加密。手动点「解读」会将未脱敏的正文片段发给所选服务商，请避开敏感来源。

## 开发

Xcode 26.3、Swift 6、iOS 17+。能安装不代表系统支持通知触发器。真机签名配置仅保存在本机，不提交到 Git。

```bash
open ios/notifybird.xcodeproj
bash tests/check.sh              # 合成数据和模拟模型
bash tests/check.sh --simulator  # 新建隔离模拟器，完成后删除
```
