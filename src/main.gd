extends Node2D


# 标上类型：否则从它们派生的局部变量用 := 推导不出类型
# (cam 现在能标 GameCamera 了 —— camera_2d.gd 已经加了 class_name；
#  反过来标成内置 Camera2D 会让 set_world_bounds()/zoom_by() 变成"方法不存在")
@onready var cam: GameCamera = $Camera2D
@onready var background: Background = $Background
@onready var board: Board = $Background/Board
@onready var timer: ScoreTimer = $Background/ScoreTimer
@onready var counter: MineCounter = $Background/MineCounter
@onready var face: StateFace = $Background/StateFace
@onready var settings_btn: Button = $UILayer/SettingsButton
@onready var settings_panel: SettingsPanel = $UILayer/SettingsPanel
@onready var game_over_panel: GameOverPanel = $UILayer/GameOverPanel
## 夜空背景(自己画的流星)。**只被喂值**：进度来自 Board，色调来自阶段机
@onready var sky: NightSky = $Backdrop/Sky
## 触摸两层。手感参数分别住在它们身上(TouchBindings 的那几个 @export，
## 以及 TouchGestures.config 这个 TouchConfig)，所以设置面板改了手感之后由这里写进去 ——
## 面板不认识这两个节点，和它不认识 Board 是同一个道理。
@onready var gestures: TouchGestures = $TouchGestures
@onready var touch: TouchBindings = $TouchBindings

var _sm: GameStateMachine      # 对局阶段机：ready → playing → won/lost
var _store: UserStore          # 本机持久化：英雄榜 + 光标颜色 + 棋盘规格
var _menu_open := false        # 菜单是否开着：唯一真相，供输入门控使用

# Called when the node enters the scene tree for the first time.
func _ready() -> void:
	# 本机持久化先起来：开机要按存档恢复棋盘规格，而 _relayout() 的几何与相机都按规格算，
	# 所以"存档 → 规格 → 布局"这个顺序不能变。
	# (add_child 会触发 UserStore._ready() → load_all()，下面拿到的就是读过存档的值)
	_store = UserStore.new()
	add_child(_store)

	# 触屏手感同样照存档恢复(没存过就是 TouchFeel 的基线)，写进生效中的那两个对象。
	# 与棋盘规格一样属于"开机的初始状态"，且不依赖任何布局
	_apply_touch_feel(_store.get_touch_feel())

	# 规格只写进规则层(校验与夹取都在 Board.apply_spec 里)。它**不开局**，
	# 而 Board._ready() 已经按脚本默认值铺过一次盘了 —— 所以规格真的变了才需要重铺。
	if board.apply_spec(_store.get_board_spec()):
		board.new_game()

	# 摆放与相机：几何全部由 _relayout() 统一负责
	_relayout()

	# 对局阶段机：ready → playing → won/lost。
	# 迁移由规则层信号驱动(在 bind 里映射)，副作用写在各自状态的 _enter 里
	_sm = GameStateMachine.new()
	# 调试开关：需要看每次进入/退出状态的 Output 时自行打开
	# _sm.is_debug = true
	# 注入状态要用到的部件(刻意不用 BaseState.agent：那得给 main 加 class_name
	# 并在状态里引用它，会和 main 引用 GameStateMachine 构成循环依赖)
	_sm.board = board
	_sm.timer = timer
	_sm.counter = counter
	_sm.face = face
	_sm.result_panel = game_over_panel
	_sm.bind(board)
	# 三个驱动标志全给 false：阶段机是纯事件驱动的，不需要每帧 update；
	# 尤其 run_input 走的是 _input 阶段，会抢在 GUI 之前吃掉事件，绝不能开
	CoreSystem.state_machine_manager.register_state_machine(
		&"game", _sm, self, &"ready", {}, false, false, false)

	# 与阶段无关的接线
	board.flags_changed.connect(func(r): counter.set_number(r))
	# 翻开进度 → 背景(0..1)。信号是**每次成功翻开才发一次**(不是每帧轮询)，
	# 所以背景的"互动"只花在玩家真的动了棋盘的时候
	board.progress_changed.connect(func(r: float) -> void: sky.set_progress(r))
	# 阶段变化 → 黄框是否跟随：只有"进行中"才需要跟指针。
	# ready(待首击)、won/lost(结算弹窗)都会盖住/等待操作，此时黄框应当停住
	# (黄框是"下一击作用在哪"的指示器，背后乱跑会让人误判)。
	_sm.state_changed.connect(_on_game_state_changed)
	# 计时器每跳一秒 → 滴答声
	timer.ticked.connect(func(): CoreSystem.audio_manager.play_sound("res://Asset/tick.wav"))

	# 音效预热。audio_manager.play_sound(路径) 是**首次调用才同步 load()**，
	# 之后才进它自己的字典缓存(audio_manager.gd:_get_audio_resource) ——
	# 所以"第一次滴答 / 第一次胜利 / 第一次踩雷"那一下会卡在读盘上。
	# 这里开局就把三个音效灌进它的缓存：用的是 addon 自己的 preload_audio()，
	# 不在项目里另搞一份缓存，也不走 resource_manager(那条路的 LAZY 语义是坏的)。
	# 注意路径要和下面 game_state_machine.gd 里 play_sound 的三处保持一致。
	for sound in ["res://Asset/tick.wav", "res://Asset/win.wav", "res://Asset/explode.wav"]:
		CoreSystem.audio_manager.preload_audio(sound, CoreSystem.AudioManager.AudioType.SOUND_EFFECT)

	# 再来一次(_restart 内部已收起弹窗)
	game_over_panel.play_again.connect(_restart)

	# 背景音乐(项目里没有 bgm.ogg;如果加进了 Asset 就启用下面这行)
	# CoreSystem.audio_manager.play_music("res://Asset/bgm.ogg", 0.0)

	# 开局 HUD(计时器归零 + 剩余雷数 + 笑脸 normal)由 ReadyState._enter 负责

	# 输掉后点表情 → 重开
	face.restart_requested.connect(_restart)
	
	
	# 开机回显：光标颜色与英雄榜都照存档来(没存过就是默认值)。
	# 存档本身在 _ready() 开头就建好了 —— 棋盘规格必须赶在 _relayout() 之前恢复
	board.set_cursor_color(_store.get_cursor_color())
	settings_panel.set_cursor_color(_store.get_cursor_color())
	settings_panel.set_best_times(_store.snapshot())
	settings_panel.set_restart_func(_restart)
	
	settings_btn.pressed.connect(_toggle_menu)
	settings_panel.apply_settings.connect(_apply_settings)
	# 手感滑条一动就来这里 —— **实时生效**，所以拖着滑条就能试出手感
	settings_panel.touch_feel_changed.connect(_apply_touch_feel)
	# 开机先让面板与"生效中的那一份"对齐(理由同下面 _apply_canvas_interaction 那句：
	# 默认恰好正确只是巧合，不是契约)
	settings_panel.set_touch_feel(_current_touch_feel())
	# 面板请求关闭(应用后 / 关闭按钮 / 手柄 B) → main 统一改 _menu_open
	settings_panel.close_requested.connect(func(): _set_menu_open(false))

	# 初始门控显式施加一次。上面那些开关的默认值恰好等于"无覆盖"，但那是巧合 ——
	# 默认值一改就会静默走样，所以唯一入口必须在装配完成后被主动调一次。
	_apply_canvas_interaction()
	# 背景的初始值同样显式喂一次(理由同上：默认恰好正确只是巧合，不是契约)
	sky.set_progress(board.revealed_progress())
	sky.set_phase(_sm.get_current_state_name())


# 唯一的新局路径：重铺棋盘 + 把阶段机推回 ready
# (HUD 复位与收起弹窗都在 ReadyState._enter 里，这里不重复)
func _restart() -> void:
	# 先把设置抽屉收起来：否则"结算弹窗 + 设置抽屉"会同时留在屏幕上，
	# 两套控件都可交互，玩家分不清自己点的是哪一个。
	# 开新局是唯一的 UI 归一化点，所以收菜单放在这里而不是各个调用点。
	_set_menu_open(false)
	board.new_game()
	_sm.transition_to(&"ready")

## 阶段变化 → 同步画布侧的交互开关。
## 放在 main 而不是各状态的 _enter 里：状态不需要知道 Board/Camera 有这些开关，
## 部件之间的接线留在装配处，和 bind() 的用意一致。
func _on_game_state_changed(_from: BaseState, to: BaseState) -> void:
	_apply_canvas_interaction()
	# 通关 → 记成绩。表在 won 状态里已经停住，elapsed 就是本局用时。
	# 只有正好等于某一档预设的棋盘才进榜(判据在 UserStore 里)，自定义尺寸不记。
	if _sm.get_current_state_name() == &"won":
		var sp := board.spec()
		if not _store.record(sp.cols, sp.rows, sp.mine_count, timer.elapsed).is_empty():
			settings_panel.set_best_times(_store.snapshot())
	# 背景换调跟着阶段走(进行中 / 通关 / 失败)。放在这里而不是各状态的 _enter 里：
	# 和上面那条一样，部件之间的接线留在装配处，状态不需要知道背景的存在
	sky.set_phase(_sm.get_current_state_name())

## 画布侧交互的统一门控(**唯一入口**)。
##
## 原则：**有 UI 覆盖时，画布侧冻结；指针本身保持自由**(否则触屏点不到抽屉里的按钮)。
## 覆盖物有两个来源，**缺一不可**：
##   - 设置抽屉开着 —— main 自己的布尔(_menu_open)。它**不等于**"状态是 paused"：
##     ready 阶段也能拉开抽屉，那时状态还是 ready，但覆盖物确实在
##   - 当前阶段自带覆盖物(结算弹窗 / 抽屉停表) —— 由阶段机回答，见
##     GameStateMachine.current_state_has_overlay()。**本函数的判据里不再出现状态名**
##     (main 别处仍有状态名，那些是"驱动迁移"用的，性质不同)
##
## **ready 阶段刻意不冻结**，理由写在阶段机那张表那里。
##
## 冻结的东西：棋盘输入、相机缩放/平移、黄框跟随、触摸层的双指平移与捏合。
## **指针本身不在冻结之列** —— 触屏上还要用它去点抽屉里的按钮与滑条。
## **计时不在其中**：停表/续表是一次阶段迁移(playing <-> paused，见 _sync_pause_state)，
## 归阶段机管 —— 计时器不持有"被挂起"标志，这里也不碰它。
func _apply_canvas_interaction() -> void:
	# 判据的两个出处：抽屉是 main 的知识，阶段覆盖物是阶段机的知识
	var overlay := _menu_open or _sm.current_state_has_overlay()
	board.set_process_unhandled_input(not overlay)
	board.pause_tracking(overlay)
	cam.set_input_enabled(not overlay)
	touch.set_input_enabled(not overlay)

# ---- 菜单(设置面板)：一个布尔记录"是否开着"，是输入门控的唯一真相 ----

func _toggle_menu() -> void:
	_set_menu_open(not _menu_open)

func _set_menu_open(open: bool) -> void:
	if _menu_open == open:
		return
	_menu_open = open
	# 抽屉开关先翻译成一次阶段迁移(停表 / 续表)，再统一施加画布侧的后果
	_sync_pause_state()
	# 开关只负责改状态，画布侧的一切后果都由 _apply_canvas_interaction() 统一施加
	_apply_canvas_interaction()
	if open:
		# 拉开之前先把"当前这一份"喂给面板：面板从不主动问棋盘与触摸层，不喂的话
		# 滑条会停在上一轮的值上，玩家一个控件都没动就点「应用」会把棋盘改回旧规格
		settings_panel.set_spec(board.spec())
		settings_panel.set_touch_feel(_current_touch_feel())
		settings_panel.open()
	else:
		settings_panel.close()
		# **收起抽屉才落盘**：拖滑条一次会发几十次改动，没必要每次都写文件。
		# UserStore.set_touch_feel 内部还有"没变就不写"的守卫，所以白开一次不落盘
		_store.set_touch_feel(settings_panel.touch_feel())

## 抽屉开着 = playing -> paused(表停)；收起 = paused -> playing(接着走)。
## 只在 playing 之间来回，另三种状态刻意都不迁移：
##   ready      —— 表本来就没走(待首击)
##   won / lost —— 表由各自状态停住；此时开抽屉也不该把表再走起来
## 这样"表该不该走"仍然只由当前阶段决定，main 不需要记住任何计时状态。
func _sync_pause_state() -> void:
	var state := _sm.get_current_state_name()
	if _menu_open and state == &"playing":
		_sm.transition_to(&"paused")
	elif not _menu_open and state == &"paused":
		_sm.transition_to(&"playing")


# 设置面板"应用"：颜色是表现层的事，规格变更交给 Board
func _apply_settings(spec: BoardSpec, cursor_color: Color) -> void:
	# 光标颜色：纯表现，总是生效，不需要重开；顺带存进本机偏好，下次开机回显
	board.set_cursor_color(cursor_color)
	_store.set_cursor_color(cursor_color)

	# 规格校验/写入都在 Board 里(规则的唯一出处)；规格没变就直接结束
	if not board.apply_spec(spec):
		return

	# 落盘的是**夹取后的实际规格**(board.spec())，不是玩家递进来的原值 ——
	# 这样存档里永远是合法值，开机读回来不用再操心被夹掉
	_store.set_board_spec(board.spec())

	_restart()      # 新局 + HUD 复位 + 收起弹窗(修掉改尺寸后笑脸/弹窗不复位)
	_relayout()     # 尺寸变了，表现层几何与相机要重算

# ---- 触屏手感：写进 / 读回生效中的那两个对象 ----

## 把手感写进**生效中的那两个对象**(真相所在)。纯赋值，**不落盘** ——
## 落盘由 _set_menu_open 在收起抽屉时做一次。
## 两个入口共用它：开机恢复存档，以及面板拖动时的实时生效(信号直接连到这里)。
func _apply_touch_feel(f: TouchFeel) -> void:
	if f == null:
		return
	var c := f.clamped()
	# 指针这一路住在 TouchBindings 上
	touch.pointer_gain = c.pointer_gain
	touch.pointer_accel = c.pointer_accel
	touch.double_tap_sec = c.double_tap_sec
	# 注意这里**不碰** touch.tap_at_touch_point：它是 TouchBindings 上的场景级 @export，
	# 不属于 TouchFeel(面板里那一栏已按需求去掉)，所以由 main.tscn 的 Inspector 说了算
	# 手势阈值这一路住在 TouchGestures.config 上
	var cfg := gestures.config
	if cfg == null:
		return
	cfg.tap_slop_ratio = c.tap_slop_ratio
	cfg.tap_max_sec = c.tap_max_sec
	cfg.drag_slop_ratio = c.drag_slop_ratio
	cfg.pinch_deadzone_ratio = c.pinch_deadzone_ratio
	# 跨字段不变式：长按阈值必须**大于**轻点窗口(tap.gd 与 long_press.gd 的注释都写了)，
	# 两者一旦相等，一次恰好卡在边界的按下会被轻点与长按同时认领。
	# 游戏里长按的处理函数目前整段被注释掉、暂时无害，但这里顺手把不变式守住，
	# 免得以后把长按接回来时踩到这个坑
	cfg.long_press_sec = maxf(cfg.long_press_sec, c.tap_max_sec + 0.05)


## 读回**生效中**的那一份(与 _apply_touch_feel 严格对称)。
## 刻意不缓存成字段：缓存会和对象上的真值分家，而那两个对象才是真相所在
func _current_touch_feel() -> TouchFeel:
	var f := TouchFeel.new()
	f.pointer_gain = touch.pointer_gain
	f.pointer_accel = touch.pointer_accel
	f.double_tap_sec = touch.double_tap_sec
	var cfg := gestures.config
	if cfg != null:
		f.tap_slop_ratio = cfg.tap_slop_ratio
		f.tap_max_sec = cfg.tap_max_sec
		f.drag_slop_ratio = cfg.drag_slop_ratio
		f.pinch_deadzone_ratio = cfg.pinch_deadzone_ratio
	return f.clamped()

# 尺寸变化后的表现层重排(几何与相机的唯一出处)
func _relayout() -> void:
	var s := board.spec()                        # BoardSpec
	background.boardColumns = s.cols             # 从唯一真值同步，不再由外部传参
	background.boardRows = s.rows
	board.position = background.board_grid_origin()
	timer.position  = background.place_display(timer,   "right", 8)
	counter.position = background.place_display(counter, "left", 8)
	face.position = background.place_display(face, "center", 0)
	background.center_in_viewport()   # 背景先居中，相机位置依赖它
	background.queue_redraw()
	# 相机中心的活动范围＝原版那一屏世界区域(棋盘中心 ± 半个视口)，
	# 范围沿用原版，夹取方式换成"中心夹取"，所以 zoom == 1 时不再被钉死
	var view: Vector2 = get_viewport_rect().size
	var board_center: Vector2 = background.position + background.board_size() / 2.0
	cam.set_world_bounds(Rect2(board_center - view / 2.0, view))
	cam.position = board_center       # 相机复位到新棋盘中心
	cam.zoom = Vector2(1, 1)          # 相机复位到新棋盘视野

# new_game 输入 → 重开(_restart 内部已收起弹窗)
func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("new_game"):
		_restart()
	elif event.is_action_pressed("setting_pane"):
		_toggle_menu()
