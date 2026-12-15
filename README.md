<p align="center">
  <img src="ios/Local/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="108" alt="知更鸟图标">
</p>

# 知更鸟 · notifybird 1.2.11

iPhone 上的私人通知收件箱。按应用和发送者分组，支持搜索、特别关注和每日简报。收集与阅读在本机完成，无需账号或 AI 模型。

[图文指南](docs/iPhone.md) · [Android 计划](docs/Android.md) · [路线图](ROADMAP.md) · [事件格式](shared/local-v1/README.md)

## 开始使用

1. 首次打开按向导添加[「知更鸟」快捷指令](https://www.icloud.com/shortcuts/dbe45f997cee449bb742e6cdbc8fd490)。设备须支持「收到通知」触发器。
2. 在快捷指令编辑页点 **App** 选择来源，确认「自动化」已开启。
3. 让选中的应用收到一条普通通知，按系统提示允许保存。回到知更鸟，第一条消息成功入库后自动进入「分组」。

**隐私**：快捷指令暂存文件为明文，入库后正文加密。手动点「解读」会将未脱敏的正文片段发给所选服务商，请避开敏感来源。

## 开发

Xcode 26.3、Swift 6、iOS 17+。能安装不代表系统支持通知触发器。真机签名配置仅保存在本机，不提交到 Git。

```bash
open ios/notifybird.xcodeproj
bash tests/check.sh              # 合成数据和模拟模型
bash tests/check.sh --simulator  # 新建隔离模拟器，完成后删除
```
