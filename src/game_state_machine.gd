extends BaseStateMachine
class_name GameStateMachine

## 扫雷的对局阶段机：ready(待首击) → playing(进行中) → won / lost
##
## 设计要点：
##  - 每个状态把自己该做的事写在 _enter() 里，不依赖"上一个状态做过什么" ——
##    迁移图会变(将来加"暂停"之类)，靠前驱的写法迟早会碎。
##  - 迁移由规则层的信号驱动(见 bind)，规则层本身不知道这台机器存在。
##  - 同一次点击可能连续迁移两次(首击即翻完所有非雷格时 started 与 won 同帧发出)，
##    所以任何状态都要能承受"一帧内进入又离开"。
##  - 部件引用由 main 注入，而不是走 BaseState.agent：用 agent 就得写
##    `agent as GameMain`，而 main 又引用了 GameStateMachine —— 两个 class_name
##    互相引用会构成循环依赖，Godot 可能拒绝编译。

## 状态要用到的部件(main 在注册之前注入)
var board: Board
var timer: ScoreTimer
var counter: MineCounter
var face: StateFace
var result_panel: GameOverPanel

## 由 main 注入棋盘事件：把"规则事件 → 阶段"的映射留在本文件里，
## 以后加规则信号也只改这一处
func bind(b: Board) -> void:
	b.started.connect(func(): transition_to(&"playing"))
	b.won.connect(func(): transition_to(&"won"))
	b.lost.connect(func(): transition_to(&"lost"))

## add_state 必须写在 _ready 里：BaseState.ready() 会调用它，
## 而 ready() 必须在 start() 之前被调用(由 main 经 state_machine_manager 触发)
func _ready() -> void:
	add_state(&"ready", ReadyState.new())
	add_state(&"playing", PlayingState.new())
	add_state(&"paused", PausedState.new())
	add_state(&"won", WonState.new())
	add_state(&"lost", LostState.new())

## 哪些阶段画面上有覆盖物(抽屉停表 / 结算弹窗)。
## **这个判据住在这里**：main 的画布门控只问一句 current_state_has_overlay()，
## 不必知道有哪些阶段、也不必知道阶段名 —— 以后加新阶段时在这里表个态就行。
##
## 注意 ready 不在表里，而且不只是"它没有覆盖物"那么简单：它**刻意不能冻** ——
## 进入 playing 的唯一途径就是棋盘收到一次点击，把 ready 也冻上会形成死锁
## (冻结输入 → 点不到棋盘 → 永远进不了 playing)。
const OVERLAY_STATES := [&"paused", &"won", &"lost"]

## 当前阶段画面上有没有覆盖物。
## 分工：门控在 main，判据在这里 —— "哪个阶段盖着东西"是阶段自己的知识，
## "盖着东西要冻哪些部件"是装配处(main)的事。
## 注意抽屉盖着**并不等于**状态是 paused：ready 阶段也能拉开抽屉，那时状态还是 ready
## 但覆盖物确实在，所以 main 那边是 `_menu_open or 本方法`，两个来源缺一不可。
func current_state_has_overlay() -> bool:
	return OVERLAY_STATES.has(get_current_state_name())

## 待首击：棋盘已铺好，计时未开始
class ReadyState extends BaseState:
	func _enter(_msg: Dictionary = {}) -> void:
		var m := state_machine as GameStateMachine
		m.timer.reset()                                  # 归零且不计时
		m.counter.set_number(m.board.remaining_mines())
		m.face.set_state("normal")
		m.result_panel.hide_result()

## 进行中：首击已翻开，计时中
class PlayingState extends BaseState:
	func _enter(_msg: Dictionary = {}) -> void:
		var m := state_machine as GameStateMachine
		# 从 paused 回来要**接着走**，不能调 start() 把 elapsed 归零。
		# 判据用阶段机自己记的 previous_state，不让计时器去猜自己该不该归零。
		if state_machine.previous_state == &"paused":
			m.timer.resume()
		else:
			m.timer.start()

## 暂停：设置抽屉盖着，表停在半途。
## **停表这件事归阶段机**：开关抽屉只是请求一次迁移，计时器自己不持有"被挂起"标志。
## 输入/相机/黄框的冻结不在这里 —— 那是 main 的 _apply_canvas_interaction 的事。
class PausedState extends BaseState:
	func _enter(_msg: Dictionary = {}) -> void:
		(state_machine as GameStateMachine).timer.pause()

## 胜利：全非雷格已翻开
class WonState extends BaseState:
	func _enter(_msg: Dictionary = {}) -> void:
		var m := state_machine as GameStateMachine
		m.timer.stop()
		m.face.set_state("win")
		m.result_panel.show_result(true)
		CoreSystem.audio_manager.play_sound("res://Asset/win.wav")

## 失败：踩到雷
class LostState extends BaseState:
	func _enter(_msg: Dictionary = {}) -> void:
		var m := state_machine as GameStateMachine
		m.timer.stop()
		m.face.set_state("lose")
		m.result_panel.show_result(false)
		CoreSystem.audio_manager.play_sound("res://Asset/explode.wav")
