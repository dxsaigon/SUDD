# player_LimboAI_SUDD_FreeCam v1.3 2025.09.01
# This script builds on Chap.C's LimboAI State Machine Tutorial 
# https://www.youtube.com/watch?v=_kHcFRhd_XA
# 3D platformer/brawler movement with camera-aligned lateral motion (left/right)
# and perspective-corrected depth motion (up/down) using screen unprojection
# to maintain consistent vertical screen movement without horizontal drift.
# Supports fixed or dynamic perspective cameras and player characters that
# are not center-aligned. 
# Developed by @dxSaigon (Thomas Grové). Free to use and distribute (CCO).

extends CharacterBody3D

# -----------------------
# State Machine
# -----------------------
@export var state_machine: LimboHSM

@onready var idle_state: LimboState = $LimboHSM/Idle
@onready var move_state: LimboState = $LimboHSM/Move
@onready var jump_state: LimboState = $LimboHSM/Jump
@onready var fall_state: LimboState = $LimboHSM/Fall
@onready var attack_state: LimboState = $LimboHSM/Attack
@onready var air_attack_state: LimboState = $"LimboHSM/Air Attack"
@onready var crouch_state: LimboState = $LimboHSM/Crouch

# -----------------------
# Character
# -----------------------
@onready var sprite: Sprite3D = $Sprite3D

const SPEED: float = 5.0
const JUMP_VELOCITY: float = 5.0
const FALL_MULTIPLIER: float = 2.5
const LOW_JUMP_MULTIPLIER: float = 2.0

var movement_input: Vector2 = Vector2.ZERO

# Jump buffer
var jump_buffer_time: float = 0.15
var jump_buffer_timer: float = 0.0

# Coyote time
const COYOTE_TIME: float = 0.1
var coyote_timer: float = 0.0

# -----------------------
# SUDD
# -----------------------
# Camera
	# 1) Map the location of your camera here. 
	# 2) Camera must not be a child of the player.
	# 3) This system supports camera X and Y rotation ONLY.
	#    Z rotation will result in non orthagonal character movement,
	#    which might be acceptable if you are creating a horror game. 
@onready var camera: Camera3D = get_node("/root/Main/Camera3D")

# Method Selector
	# Method    Performance   Camera X     Slope Support
	#------------------------------------------------------
	# Simple     ~50 ops      0° → -15°    yes
	# RayPlanar ~120 ops      0° → -90°    horizontal only
	# RaySlope  ~160 ops      0° → -90°    yes
@export_enum("Simple", "RayPlanar", "RaySlope") var SUDD_method: int = 0

# Maintain planar depth history for smoothing, can delete if you only use SUDD Simple
var depth_history := [
	Vector3(0, 0, -1),
	Vector3(0, 0, -1),
	Vector3(0, 0, -1)
]

# Wall Slide Fix
@export var wallslide_fix: bool = true # Inspector Toggle


# -----------------------
# Initialization
# -----------------------
func _ready() -> void:
	_initialize_state_machine()

func _initialize_state_machine() -> void:
	state_machine.add_transition(idle_state, move_state, "to_move")
	state_machine.add_transition(idle_state, crouch_state, "to_crouch")
	state_machine.add_transition(move_state, idle_state, "to_idle")
	state_machine.add_transition(move_state, crouch_state, "to_crouch")
	state_machine.add_transition(crouch_state, idle_state, "to_idle")
	state_machine.add_transition(fall_state, idle_state, "to_idle")
	state_machine.add_transition(fall_state, move_state, "to_move")
	state_machine.add_transition(state_machine.ANYSTATE, jump_state, "to_jump")
	state_machine.add_transition(state_machine.ANYSTATE, fall_state, "to_fall")
	state_machine.initial_state = idle_state
	state_machine.initialize(self)
	state_machine.set_active(true)

# -----------------------
# Input Helpers
# -----------------------
func check_jump_input() -> void:
	if jump_buffer_timer > 0.0 and is_on_floor():
		state_machine.dispatch("to_jump")
		jump_buffer_timer = 0.0

func check_crouch_input() -> void:
	if Input.is_action_just_pressed("crouch"):
		state_machine.dispatch("to_crouch")

func update_sprite_direction() -> void:
	if movement_input.x != 0.0:
		sprite.flip_h = movement_input.x < 0.0
		

# -------------------------------------------------------
# Depth Calculation Helpers 
# can be removed if you only use the SUDD Simple method
# -------------------------------------------------------
func _compute_planar_depth(player_pos: Vector3, ray_origin: Vector3, ray_dir: Vector3, floor_normal: Vector3) -> Vector3:
	var planar_plane: Plane = Plane(Vector3.UP, player_pos.y)
	var planar_point = planar_plane.intersects_ray(ray_origin, ray_dir)
	var planar_depth: Vector3
	if planar_point != null:
		planar_depth = planar_point - player_pos
		planar_depth -= floor_normal * planar_depth.dot(floor_normal)
		if planar_depth.length_squared() < 0.001:
			planar_depth = Vector3(0, 0, -1)
	else:
		planar_depth = Vector3(0, 0, -1)
	return planar_depth.normalized()


func _apply_slope_override(depth_dir: Vector3, blended_planar: Vector3, floor_normal: Vector3, player_pos: Vector3, ray_origin: Vector3, ray_dir: Vector3) -> Vector3:
	var slope_plane_bias: float = 0.00
	var slope_plane: Plane = Plane(floor_normal, player_pos - Vector3(0, slope_plane_bias, 0))
	var slope_point = slope_plane.intersects_ray(ray_origin, ray_dir)
	if slope_point != null:
		var slope_depth: Vector3 = slope_point - player_pos
		slope_depth -= floor_normal * slope_depth.dot(floor_normal)
		if slope_depth.length_squared() >= 0.001:
			slope_depth = slope_depth.normalized()
			if slope_depth.dot(blended_planar) > 0.5:
				return slope_depth
			else:
				print("Slope plane misaligned, using planar depth")
		else:
			print("Slope plane too small, using planar depth")
	else:
		print("Slope plane miss, using planar depth")
	return blended_planar  # fallback


# -------------------------------------
# Screen Unprojection Depth Direction 
# -------------------------------------
func get_depth_direction() -> Vector3:
	var player_pos: Vector3 = global_transform.origin
	
	if SUDD_method == 0: # Simple
		var screen_pos: Vector2 = camera.unproject_position(player_pos)
		var screen_offset: Vector2 = screen_pos + Vector2(0, -200.0)
		var cam_to_player: Vector3 = player_pos - camera.global_transform.origin
		var depth: float = cam_to_player.dot(camera.global_transform.basis.z)
		var world_offset: Vector3 = camera.project_position(screen_offset, depth)
		var depth_direction: Vector3 = world_offset - player_pos
		if depth_direction.length_squared() == 0.0:
			return Vector3(0, 0, -1)
		return depth_direction.normalized()
	else:
		var screen_pos: Vector2 = camera.unproject_position(player_pos)
		var screen_offset: Vector2 = Vector2(screen_pos.x, screen_pos.y + 20.0)
		var ray_origin: Vector3 = camera.project_ray_origin(screen_offset)
		var ray_dir: Vector3 = camera.project_ray_normal(screen_offset)
		var floor_normal: Vector3 = get_floor_normal() if is_on_floor() else Vector3.UP
		
		var planar_depth: Vector3 = _compute_planar_depth(player_pos, ray_origin, ray_dir, floor_normal)
		depth_history.append(planar_depth)
		if depth_history.size() > 3:
			depth_history.pop_front()
		var blended_planar: Vector3 = (depth_history[0] + depth_history[1] + depth_history[2]).normalized()
		var depth_direction: Vector3 = blended_planar

		if SUDD_method == 2: # RaySlope
			depth_direction = _apply_slope_override(depth_direction, blended_planar, floor_normal, player_pos, ray_origin, ray_dir)

		return depth_direction



# -----------------------
# Apply Movement
# -----------------------
func apply_movement(delta: float) -> void:
	var current_y: float = velocity.y
	velocity = Vector3.ZERO

	var right: Vector3 = camera.global_transform.basis.x
	right.y = 0
	right = right.normalized()

	var depth: Vector3 = get_depth_direction()
	var move_dir: Vector3 = movement_input.x * right + movement_input.y * depth
	var xz_vel: Vector2 = Vector2(move_dir.x, move_dir.z)

	if xz_vel.length_squared() > 0.001:
		xz_vel = xz_vel.normalized() * SPEED
		velocity.x = xz_vel.x
		velocity.z = xz_vel.y
	else:
		velocity.x = move_toward(velocity.x, 0, SPEED * delta)
		velocity.z = move_toward(velocity.z, 0, SPEED * delta)

	velocity.y = current_y

	# Debug Movement 
	#print("Movement: Input=%s, Vel=%s, Speed=%s" % [movement_input, velocity, Vector2(velocity.x, velocity.z).length()])

# ----------------------- 
# Physics Update 
# -----------------------
func _physics_process(delta: float) -> void:
	# Read movement input
	movement_input = Input.get_vector("left", "right", "up", "down")

	# Jump buffer
	if Input.is_action_just_pressed("jump"):
		jump_buffer_timer = jump_buffer_time

	# Update coyote timer
	if is_on_floor():
		coyote_timer = COYOTE_TIME
	else:
		coyote_timer -= delta

	# Check jump condition
	if jump_buffer_timer > 0.0 and coyote_timer > 0.0:
		state_machine.dispatch("to_jump")
		jump_buffer_timer = 0.0
		coyote_timer = 0.0
	else:
		if jump_buffer_timer > 0.0:
			jump_buffer_timer -= delta

	# Apply gravity
	if not is_on_floor():
		var gravity_delta: Vector3 = get_gravity() * delta

		if velocity.y < 0: # Falling
			gravity_delta *= FALL_MULTIPLIER
		elif velocity.y > 0 and not Input.is_action_pressed("jump"): # Released jump early
			gravity_delta *= LOW_JUMP_MULTIPLIER

		velocity += gravity_delta

	# --------------------------------------
	# Wall horizontal-slide fix (pre-move)
	# --------------------------------------
	var HORIZONTAL_DEADZONE: float = 0.1
	if wallslide_fix:
		for i in get_slide_collision_count():
			var collision = get_slide_collision(i)
			var n = collision.get_normal()

			# Ignore floor/ceiling
			var up_dot = n.dot(Vector3.UP)
			if abs(up_dot) > 0.7: 
				continue

			# Only apply fix if horizontal input is within deadzone (depth-only)
			if abs(movement_input.x) < HORIZONTAL_DEADZONE:
				# Compute depth direction in world space
				var depth_dir: Vector3 = (movement_input.y * get_depth_direction()).normalized()
				depth_dir.y = 0.0

				# Check if player is pushing into the wall
				if depth_dir.dot(n) < -0.01:
					# Hard zero horizontal X to prevent sliding
					velocity.x = 0.0

	# Move character
	move_and_slide()
