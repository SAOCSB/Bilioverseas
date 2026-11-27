# Bilioverseas 续签（BiliSigner）

Mac 上的菜单栏小工具：让用**免费 Apple ID** 自签的 Bilioverseas 一直能在自己的 iPhone 上打开，并跟着仓库的新提交自动更新。

免费 Apple ID 签出来的 App 只有 7 天有效，过期就打不开，要重新签名、重新安装。这个工具替你做这件事：在 Mac 上编译，到时候向 Apple 要一份新的签名，签好装到手机上。它适合手边有一台常用的 Mac、装了 Xcode、不想每周手动续签的人。同一份编译结果也可以导出成未签名的 IPA，交给 AltStore 之类的工具自己签。

## 需要什么

- macOS 13 或更新；
- Xcode，并且在 Xcode → Settings → Accounts 里加过一次自己的 Apple ID（免费账号就行）；
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)：`brew install xcodegen`；
- iPhone 和这台 Mac 配对过（用数据线连一次，在手机上点「信任」，在 Xcode 的 Window → Devices and Simulators 里能看到它），并且打开了开发者模式（设置 → 隐私与安全性 → 开发者模式）。

## 安装和卸载

```bash
cd Tools/BiliSigner
./install.sh
```

脚本会编译这个工具，把 App 放到 `~/Applications/BiliSigner.app`（显示的名字是「Bilioverseas 续签」），设成登录时启动并马上启动；如果有 `~/.local/bin` 这个文件夹，还会在里面放一个 `bilisign` 命令。以后要更新这个工具，`git pull` 之后再运行一次 `./install.sh`。

- `./install.sh --no-agent`：不设置、也不启动「登录时启动」，App 自己打开；
- `./install.sh --uninstall`：退出并删除 App 和登录任务。数据文件夹会留下，不要了自己删。

以前用过旧的 autosign 脚本（`~/Developer/BiliOverseas-autosign`）的话，`install.sh` 会沿用它的 XcodeGen、代码仓库和设置，并停掉它每小时运行一次的任务；旧文件夹本身不动，确认新工具好用之后可以删掉。

## 第一次使用

1. **解锁 Mac**。向 Apple 申请签名只能在 Mac 解锁、屏幕亮着的时候做。
2. 点菜单栏右上角的印章图标 →「安装到 iPhone」。iPhone 要和 Mac 连同一个 Wi-Fi，或者插着数据线。第一次要编译，需要几分钟，菜单第一行会显示做到哪一步了。
3. 装好后，在 iPhone 上打开 设置 → 通用 → VPN 与设备管理，信任开发者（你自己的 Apple ID）。

在点「安装到 iPhone」之前，这个工具不会往任何手机上装东西；点过一次之后，续签和更新才是自动的。这一次没能装完（手机不在旁边、Xcode 还开着……）也不用再点，之后的检查会接着做。如果后来在手机上把 App 删了，它会发现并停止自动续签，想装回来就再点一次「安装到 iPhone」。

手机上如果还有 AltStore 签的那一份：两份的 Bundle ID 不同，是两个互相独立的 App，登录状态、设置、离线缓存各管各的。可以同时留着，也可以删掉其中一份。

## 之后它自己做什么

App 启动后、每次解锁或唤醒 Mac 后、以及每 20 分钟，它会看一遍有没有事要做：

- **续签**：手机上的签名剩不到 4 天时，向 Apple 要一份新的签名，重新签好装上，大约每 3 到 4 天一次。**只在 Mac 解锁、屏幕亮着、最近 5 分钟内有人用过的时候**才去要，整个过程几秒钟。
- **更新**：仓库有新提交时（最多每半小时查一次），编译新版本并装到手机上。手机要连得上（同一个 Wi-Fi 或数据线），而且 App 没有在手机上开着：安装会把正在用的 App 关掉，所以它等你关掉之后再装。签名剩不到 24 小时就不等了。
- **Mac 锁屏时**只做不碰 Apple ID 的事：编译、用手头还有效的签名（描述文件）签名、安装。需要新签名的事留到解锁之后。
- 新版本编译不过时，手机上保留旧版本，通知一次。
- 需要你动手的事（退出 Xcode、重新登录、签名快到期而手机连不上……）会发通知，菜单里也会有一行 ⚠︎。

菜单栏图标：印章带勾是一切正常，两个转圈的箭头是正在工作，三角感叹号是有事需要你处理。

## 为什么 Xcode 以前总是丢 Apple ID，这个工具怎么办

Xcode 把 Apple ID 的登录凭证存在钥匙串里，Mac 锁屏时读不出来。在 Xcode 27 上，如果锁屏时有签名任务（`xcodebuild -allowProvisioningUpdates`）去读账号，读不到，Xcode 就把这个账号从自己的账号列表里删掉，之后只能重新登录。旧脚本每小时跑一次，Mac 又经常锁着，所以账号隔三差五就丢。

这个工具的做法：

- 把工作分成三步：编译（不签名）、申请签名、签名并安装。只有「申请签名」会碰 Apple ID，而且它只编译一个空壳工程，几秒钟就完。
- 「申请签名」之前先确认 Mac 是解锁的、屏幕是亮的；进行当中一旦锁屏，立刻停掉。锁着的时候绝不碰账号。
- 平时记下 Xcode 的账号列表（只是偏好设置里的账号标识，没有密码）。发现列表被清空时，在下一次申请签名之前把它写回去；凭证还在钥匙串里，通常不用重新登录。写回去要求 Xcode 没有在运行，所以 Xcode 开着时它会请你先退出 Xcode。
- 写回去也不管用时（比如凭证本身过期了），它会明说：在 Xcode → Settings → Accounts 里重新登录一次，然后点「立即续签」。

它不读取、也不保存你的 Apple ID 密码。

## 菜单

上半部分是状态：签名还剩多久、哪天到期；手机上是哪个版本、是不是最新；Xcode 账号的情况；上一次做了什么；⚠︎ 开头的行是现在有什么事卡住了，能一键解决的，下面会跟一个按钮（「退出 Xcode 以恢复账号」「打开 Xcode 去登录」）。

| 菜单项 | 作用 |
|---|---|
| 安装到 iPhone | 把 App 装到手机上，并从此自动续签、更新（还没装时显示） |
| 立即续签 | 现在就续签：申请新的签名，重新装到手机上 |
| 检查并安装更新 | 现在就检查有没有新版本并安装，即使 App 正在手机上开着 |
| 取消 | 停掉正在进行的任务（工作时显示） |
| 导出安装包（AltStore 用） | 把最新版本打成未签名的 IPA，放进数据文件夹的 `exports/`，并在访达里显示 |
| 自动续签 | 关掉后不再自己续签，仍然可以手动点「立即续签」 |
| 自动更新 | 关掉后不再自己装新版本，仍然可以手动点「检查并安装更新」 |
| 登录时启动 | 登录 Mac 后自动打开这个工具；改动从下次登录起生效 |
| 选择设备 | 配对了不止一台 iPhone / iPad 时，选装到哪一台 |
| 查看日志 | 打开日志文件 |
| 打开数据文件夹 | 在访达里打开数据文件夹 |
| 退出 | 退出这个工具，并停掉正在进行的任务 |

## 命令行

命令是 `bilisign`；没有 `~/.local/bin` 的话，用 `~/Applications/BiliSigner.app/Contents/MacOS/BiliSigner`。

| 命令 | 作用 |
|---|---|
| `bilisign status` | 现在的情况（菜单上半部分那几行），不联网、不连手机 |
| `bilisign install` | 安装到 iPhone，之后自动续签和更新 |
| `bilisign renew` | 立即续签 |
| `bilisign update` | 检查并安装更新 |
| `bilisign run` | 自动任务跑一遍，和菜单栏 App 定时做的一样 |
| `bilisign build` | 只编译最新版本 |
| `bilisign export [文件夹]` | 导出未签名的 IPA，打印文件的路径 |
| `bilisign doctor` | 逐项检查环境：每项 ✓ 或 ✗，✗ 的后面写着怎么办 |
| `bilisign account` | Xcode 账号列表和「记住、放回去」的情况，只看不改 |
| `bilisign config` | 显示设置；`bilisign config set <键> <值>` 修改 |
| `bilisign agent install` / `remove` / `status` | 设置、取消、查看登录时启动 |
| `bilisign help` | 用法 |

`install`、`renew`、`update` 在需要先退出 Xcode 时会问一句；加上 `--quit-xcode` 表示不用问、直接退出。

退出码：0 完成，1 失败或没有完成，2 用法不对，3 另一个续签任务正在进行（菜单栏 App 和命令行用同一个数据文件夹，同一时间只跑一个任务）。

## 数据文件夹和设置

所有数据都在 `~/Library/Application Support/BiliSigner/`：

| 内容 | 说明 |
|---|---|
| `config.json` | 设置，见下面 |
| `state.json` | 工具自己记的事：手机上装的是哪个版本、签名哪天到期、记住的 Xcode 账号列表等。删掉也不要紧，只是要再点一次「安装到 iPhone」 |
| `repo/` | 仓库的克隆 |
| `builds/` | 各个版本的未签名编译结果；续签时直接拿来重新签名，不用重编 |
| `profiles/` | 正在用的签名描述文件 |
| `exports/` | 导出的 IPA |
| `logs/` | `signer.log` 是主日志；`last-build.log`、`last-profile.log`、`last-sign.log` 是最近一次编译、申请签名、签名的完整输出 |
| `xcodegen/` | 放在这里的 XcodeGen 比 Homebrew 装的优先 |
| `DerivedData/`、`work/` | 编译和签名用的临时文件，可以删 |

`config.json` 里每一项都可以不写，不写就用默认值。用 `bilisign config set <键> <值>` 改（`teamID`、`bundleID`、`deviceUDID`、`autoRenew`、`autoUpdate`、`branch`、`repoURL`），其余的直接编辑文件：

| 键 | 默认 | 说明 |
|---|---|---|
| `teamID` | 自动 | 用哪个开发团队签名。自动 = 正在用的描述文件所属的团队，没有的话是 Xcode 里唯一的那个团队 |
| `bundleID` | 自动 | 手机上这份 App 的 Bundle ID。自动 = `io.github.bilioverseas.app.<团队 ID>`：免费账号的 Bundle ID 不能和别人的重复，所以带上团队 ID |
| `deviceUDID` | 自动 | 装到哪台设备。自动 = 只配对了一台时就用那台；也可以在菜单的「选择设备」里选 |
| `autoRenew` | `true` | 自动续签 |
| `autoUpdate` | `true` | 自动安装新版本 |
| `renewWhenHoursLeft` | `96` | 签名剩余少于这么多小时就续签（12 到 150 之间） |
| `urgentHoursLeft` | `24` | 剩余少于这么多小时算快到期：不再等手机上的 App 关掉，并且通知你是什么事卡住了 |
| `repoURL` | `https://github.com/SAOCSB/Bilioverseas.git` | 编译哪个仓库 |
| `branch` | `claude/ios-overseas-client` | 跟哪个分支 |
| `scheme`、`productName` | `BiliOverseas` | Xcode 的 scheme 和产物的名字，一般不用改 |

**Xcode 里有不止一个团队**（比如既有个人团队又有公司团队）时，工具不知道该用哪个，会提示「找不到开发团队」（`bilisign doctor` 会说有几个）。指定一下：

```bash
bilisign config set teamID ABCDE12345      # 换成你自己的 10 位团队 ID
bilisign config set teamID auto            # 改回自动
```

团队 ID 可以这样查：`defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier`，输出里 `teamID` 后面的就是。

## 提示是什么意思

| 提示 | 意思和做法 |
|---|---|
| 等你解锁并使用 Mac 时自动申请新签名 | 该续签了，但 Mac 锁着，或者有一阵没人用了。解锁用一会儿，它自己完成 |
| Xcode 的账号列表被清空了：退出 Xcode 后可自动恢复，不用重新登录 | Xcode 把 Apple ID 从列表里删了。退出 Xcode（菜单和通知里有按钮），工具会把账号放回去 |
| 需要在 Xcode 里登录 Apple ID / 需要重新登录 Apple ID | 放回去也不行，或者从来没登录过。打开 Xcode → Settings → Accounts，点左下角的 + 登录，然后点「立即续签」 |
| 等 iPhone 连上 | 手机不在同一个 Wi-Fi、没插线，或者关着。连上之后自动继续 |
| App 正在手机上使用，关掉后自动安装 | 不想打断你。在手机上把 App 从后台划掉，下一次检查时就会装 |
| 申请签名（或安装、编译）刚试过，某个时间后自动再试 | 这一步刚才没有成，隔一阵再试，免得反复碰壁。想马上再试就手动点一次「立即续签」或「检查并安装更新」 |
| Apple 没有给出可用的签名文件 | 这次向 Apple 申请签名没有拿到能用的描述文件，过几个小时会自己再试；`logs/last-profile.log` 里有 Xcode 的原话 |
| 找不到开发团队 | Xcode 里没有登录 Apple ID，或者有不止一个团队（见上面的 `teamID`） |
| 没有选定设备 | 配对了不止一台设备，或者一台也没发现：在「选择设备」里选。只配对了一台时选不选都行，「安装到 iPhone」会自己用它 |
| 新版本编译不过，手机上保留旧版本 | 仓库最新的提交编译出错，等下一个提交就好；`logs/last-build.log` 里有详情 |
| 免费账号到上限了 | 7 天内最多 10 个 App ID，一台设备最多 3 个自签 App：删掉手机上别的自签 App，或者过几天再试 |
| Xcode 需要先打开一次 | Xcode 更新之后要同意协议、安装组件：打开一次 Xcode |
| iPhone 锁着 / 开发者模式关了 | 解锁手机；或者在 设置 → 隐私与安全性 → 开发者模式 里打开，然后重启手机 |
| 这台 iPhone 还没登记到你的开发团队 | 让手机连上 Mac 再试一次，会自动登记 |
| 签名用的证书用不了 | 解锁 Mac 再试；弹出钥匙串授权框时输入 Mac 的登录密码，点「始终允许」 |
| 签名快到期了 / 签名已过期 | 续签被上面的某件事卡住了，通知里写着是哪件 |
| 检查不了更新 | 已经一天连不上 GitHub，看看网络 |
| 另一个续签任务正在进行 | 菜单栏 App 和命令行同一时间只跑一个任务，等它结束 |

拿不准的时候，先看 `bilisign doctor` 和 `logs/signer.log`。

## 限制

- 免费 Apple ID 的规矩改不了：签名 7 天有效；7 天内最多新建 10 个 App ID；一台设备上最多 3 个自签 App。
- 续签和更新都要把 App 重新装一遍，手机必须连得上：和 Mac 同一个 Wi-Fi，或者插着数据线。带着手机出门超过 7 天，App 会过期，回来连上之后自动装回来，App 里的数据不会丢。
- 新的签名只能在 Mac 解锁并且有人在用的时候申请。Mac 锁着放上一周，签名同样会过期。
- 「把账号放回去」靠的是 Xcode 现在的做法（凭证留在钥匙串里，把账号标识写回去就能认出来）。Apple 改了它就可能不灵，那时需要在 Xcode 里重新登录。
- 通知要在第一次询问时点「允许」。没有允许时，通知改由系统的 `osascript` 发出，显示成「脚本编辑器」的通知，上面没有按钮。
- 一次只管一台设备、一个 App；App 里不能带扩展（Bilioverseas 没有）。

## 开发

```bash
swift build          # 编译
swift test           # 运行 BiliSignerCore 的单元测试
```

- `Sources/BiliSignerCore`：全部逻辑（什么时候该做什么、编译、申请签名、签名、安装、Xcode 账号的记住和放回、菜单的内容）。对外的每一种操作都在协议后面，测试用假的实现来跑。
- `Sources/BiliSigner`：菜单栏 App 和命令行，只负责调用上面的逻辑并把结果显示出来。
- 环境变量 `BILISIGNER_HOME` 可以把数据文件夹换到别处，试东西时用。
