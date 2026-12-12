#include "ble_service.h"

#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include <zephyr/bluetooth/att.h>
#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/hci.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/atomic.h>
#include <zephyr/sys/byteorder.h>
#include <zephyr/sys/util.h>

#include "juxta_id.h"
#include "juxta_prod.h"
#include "juxta_rtt_log.h"
#include "juxta_settings.h"
#include "juxta_time.h"
#include "juxta_vdd.h"

LOG_MODULE_REGISTER(juxta_ble_service, LOG_LEVEL_INF);

#define NODE_RESPONSE_MAX_SIZE 512
#define GATEWAY_COMMAND_MAX_SIZE 512

/* Incoming write: just a filename ("JXS20260508.csv" = 15 chars + null). */
#define FILENAME_WRITE_MAX_SIZE JUXTA_FILE_NAME_LEN

/* Outgoing listing: JUXTA_MAX_FILES entries, each up to ~24 chars ("name|size;")
 * plus the terminal "EOF" token.  At JUXTA_MAX_FILES=72 that is ~1732 chars
 * worst case; 2048 gives headroom for a 24-day deployment + EOF + null.
 * The buffer is sent in MTU-sized slices over the filename characteristic
 * (see send_file_listing / send_next_listing_chunk); the iOS client buffers
 * chunks until it sees the trailing "...;EOF" or a standalone "EOF" frame. */
#define FILENAME_LISTING_MAX_SIZE 2048

static struct juxta_log_context *log_ctx;
static struct bt_conn *current_conn;
static bool production_ready;
static int32_t (*battery_mv_getter)(void);
/* NOR fill level pushed by main.c (see juxta_ble_set_memory_level): Node
 * reads must not walk NOR regions on the BT RX thread. */
static uint8_t cached_memory_level;
static uint16_t current_mtu = 23;
static bool connected;
static bool transfer_active;
static bool transfer_eof_pending; /* EOF notification queued; finish when it drains */
static bool indication_pending;
/* File body is notified, not indicated. Several packets stay in flight; the
 * completion callback only means a local buffer freed, so the phone checks
 * the listing size and retries the file if bytes were dropped. */
#define TRANSFER_NOTIFY_DEPTH 6
static atomic_t transfer_notify_inflight;
static uint8_t transfer_gen;
static bool transfer_pumping;
static struct bt_gatt_notify_params transfer_notify_params;
static struct k_work_delayable transfer_kick_work;
static atomic_t datetime_synced;
/* Delayed Deployment start (unix UTC, 0 = none). RAM only: cleared every sync. */
static atomic_t deploy_at;
static char node_response[NODE_RESPONSE_MAX_SIZE];
static char gateway_command[GATEWAY_COMMAND_MAX_SIZE];
static char filename_write[FILENAME_WRITE_MAX_SIZE];	 /* received from iOS */
static char filename_listing[FILENAME_LISTING_MAX_SIZE]; /* sent to iOS */
static uint8_t transfer_chunk[JUXTA_TRANSFER_CHUNK_SIZE];
static struct juxta_file_entry transfer_entry;
static uint32_t transfer_offset;

/* Chunked filename-listing transmit state.  juxta_log_list_files() builds
 * the full "name|size;name|size;...EOF" payload into `filename_listing`,
 * then send_file_listing() streams it out in MTU-sized slices over the
 * existing indication path.  The iOS client buffers indications until it
 * sees the trailing "...;EOF" (handled in ContentView.handleFilenameCharacteristicUTF8),
 * so no extra framing is required — `juxta_log_list_files` already terminates
 * with "EOF" and that lands at the end of the last slice. */
static size_t listing_tx_len;
static size_t listing_tx_offset;
static bool listing_tx_active;

static const struct bt_gatt_attr *filename_char_attr;
static const struct bt_gatt_attr *file_transfer_char_attr;
static struct bt_gatt_indicate_params filename_ind_params;

static void continue_file_transfer(void);

void juxta_ble_set_battery_mv_source(int32_t (*getter)(void))
{
	battery_mv_getter = getter;
}

void juxta_ble_set_production_ready(void)
{
	production_ready = true;
}

void juxta_ble_set_memory_level(uint8_t percent)
{
	cached_memory_level = percent > 100U ? 100U : percent;
}

bool juxta_ble_datetime_synced(void)
{
	return atomic_get(&datetime_synced) != 0;
}

void juxta_ble_clear_datetime_synced(void)
{
	atomic_set(&datetime_synced, 0);
}

uint32_t juxta_ble_deploy_at(void)
{
	return (uint32_t)atomic_get(&deploy_at);
}

void juxta_ble_clear_deploy_at(void)
{
	atomic_set(&deploy_at, 0);
}

/* LiPo curve kept for reference companions; Tag uses CR2032 estimate. */
static uint8_t batt_mv_to_percent(int32_t mv)
{
	if (mv < 0) {
		return 0U;
	}

	return juxta_vdd_mv_to_percent_cr2032(mv);
}

int juxta_ble_get_device_id(char *device_id)
{
	if (!device_id) {
		return -EINVAL;
	}

	return juxta_id_format_from_bt(device_id, JUXTA_ID_LEN,
				       juxta_settings_get()->is_basestation != 0U);
}

static int extract_string(const char *json, const char *key, char *out, size_t out_size)
{
	char pattern[40];
	const char *p;
	const char *start;
	const char *end;

	(void)snprintf(pattern, sizeof(pattern), "\"%s\":", key);
	p = strstr(json, pattern);
	if (!p)
	{
		return -ENOENT;
	}

	start = strchr(p + strlen(pattern), '"');
	if (!start)
	{
		return -EINVAL;
	}
	start++;
	end = strchr(start, '"');
	if (!end)
	{
		return -EINVAL;
	}

	size_t len = MIN((size_t)(end - start), out_size - 1U);
	memcpy(out, start, len);
	out[len] = '\0';
	return 0;
}

/* subjectId / experiment end up verbatim in JXS CSV rows on NOR.  Keep them
 * printable ASCII with no CSV delimiters: a raw 0xFF would read as "erased"
 * to the boot-time end scan, and ',' / '"' / control bytes would break the
 * column layout.  Anything else becomes '_'. */
static void sanitize_csv_text(char *s)
{
	for (; *s != '\0'; s++)
	{
		uint8_t c = (uint8_t)*s;

		if (c < 0x20U || c > 0x7EU || c == ',' || c == '"')
		{
			*s = '_';
		}
	}
}

static int extract_u32(const char *json, const char *key, uint32_t *value)
{
	char pattern[40];
	const char *p;

	(void)snprintf(pattern, sizeof(pattern), "\"%s\":", key);
	p = strstr(json, pattern);
	if (!p)
	{
		return -ENOENT;
	}

	if (sscanf(p + strlen(pattern), "%u", value) != 1)
	{
		return -EINVAL;
	}
	return 0;
}

/* Parse a JSON number (int or float). Rejects missing keys and JSON null. */
static int extract_f64(const char *json, const char *key, double *value)
{
	char pattern[40];
	const char *p;

	if (!json || !key || !value)
	{
		return -EINVAL;
	}

	(void)snprintf(pattern, sizeof(pattern), "\"%s\":", key);
	p = strstr(json, pattern);
	if (!p)
	{
		return -ENOENT;
	}

	p += strlen(pattern);
	while (*p == ' ' || *p == '\t')
	{
		p++;
	}
	if (strncmp(p, "null", 4) == 0)
	{
		return -EINVAL;
	}

	if (sscanf(p, "%lf", value) != 1)
	{
		return -EINVAL;
	}
	return 0;
}

static bool extract_bool_true(const char *json, const char *key)
{
	char pattern[48];
	const char *p;

	(void)snprintf(pattern, sizeof(pattern), "\"%s\":", key);
	p = strstr(json, pattern);
	return p && (strstr(p, "true") == p + strlen(pattern) ||
				 strstr(p, " true") == p + strlen(pattern));
}

static int extract_bool(const char *json, const char *key, bool *value)
{
	char pattern[48];
	const char *p;

	if (!value)
	{
		return -EINVAL;
	}

	(void)snprintf(pattern, sizeof(pattern), "\"%s\":", key);
	p = strstr(json, pattern);
	if (!p)
	{
		return -ENOENT;
	}

	p += strlen(pattern);
	while (*p == ' ' || *p == '\t')
	{
		p++;
	}
	if (strncmp(p, "true", 4) == 0)
	{
		*value = true;
		return 0;
	}
	if (strncmp(p, "false", 5) == 0)
	{
		*value = false;
		return 0;
	}
	return -EINVAL;
}

static int generate_node_response(char *buffer, size_t buffer_size)
{
	char device_id[JUXTA_DEVICE_ID_LEN];
	const struct juxta_settings *settings = juxta_settings_get();
	uint8_t battery_level = 0U;
	/* Cached by main.c (log init + vitals cadence): computing this walks a
	 * NOR region with a main-thread-only buffer — never do it on BT RX. */
	uint8_t memory_level = cached_memory_level;

	(void)juxta_ble_get_device_id(device_id);

	if (battery_mv_getter)
	{
		battery_level = batt_mv_to_percent(battery_mv_getter());
	}

	int written = snprintf(buffer, buffer_size,
						   "{\"firmwareVersion\":\"%s\","
						   "\"batteryLevel\":%u,"
						   "\"memoryLevel\":%u,"
						   "\"deviceId\":\"%s\","
						   "\"subjectId\":\"%s\","
						   "\"experiment\":\"%s\","
						   "\"advInterval\":%u,"
						   "\"scanInterval\":%u,"
						   "\"inactivityMultiplier\":%u,"
						   "\"motionLogging\":%s,"
						   "\"isBaseStation\":%s,"
						   "\"deployAt\":%u}",
						   JUXTA_FIRMWARE_VERSION, battery_level, memory_level, device_id,
						   settings->subject_id, settings->experiment, settings->adv_interval_s,
						   settings->scan_interval_s,
						   (unsigned int)settings->inactivity_multiplier,
						   settings->motion_logging != 0U ? "true" : "false",
						   settings->is_basestation != 0U ? "true" : "false",
						   (unsigned int)juxta_ble_deploy_at());

	if (written < 0 || written >= (int)buffer_size)
	{
		return -ENOSPC;
	}

	return written;
}

static ssize_t read_node_char(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
							  uint16_t len, uint16_t offset)
{
	ARG_UNUSED(attr);

	int response_len = generate_node_response(node_response, sizeof(node_response));
	if (response_len < 0)
	{
		return BT_GATT_ERR(BT_ATT_ERR_UNLIKELY);
	}

	return bt_gatt_attr_read(conn, attr, buf, len, offset, node_response, (uint16_t)response_len);
}

static int send_indication(struct bt_conn *conn, const struct bt_gatt_attr *attr, const void *data,
						   uint16_t len, bt_gatt_indicate_func_t func)
{
	struct bt_gatt_indicate_params *params;

	if (!conn || !attr || !data || len == 0U)
	{
		return -EINVAL;
	}
	if (indication_pending)
	{
		return -EBUSY;
	}

	params = &filename_ind_params;
	memset(params, 0, sizeof(*params));
	params->attr = attr;
	params->data = data;
	params->len = len;
	params->func = func;

	int rc = bt_gatt_indicate(conn, params);
	if (rc == 0)
	{
		indication_pending = true;
	}
	return rc;
}

static int send_next_listing_chunk(void);

static void filename_indication_confirmed(struct bt_conn *conn,
										  struct bt_gatt_indicate_params *params, uint8_t err)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(params);

	indication_pending = false;
	if (err != 0U)
	{
		LOG_WRN("filename indication failed: 0x%02x", err);
		listing_tx_active = false;
		listing_tx_len = 0;
		listing_tx_offset = 0;
		return;
	}

	if (listing_tx_active)
	{
		/* Drive the next slice; on completion this short-circuits and
		 * clears listing_tx_active itself. */
		(void)send_next_listing_chunk();
	}
}

static void transfer_notify_done(struct bt_conn *conn, void *user_data)
{
	ARG_UNUSED(conn);

	if ((uint8_t)(uintptr_t)user_data != transfer_gen)
	{
		return;
	}
	if (atomic_get(&transfer_notify_inflight) > 0)
	{
		atomic_dec(&transfer_notify_inflight);
	}
	continue_file_transfer();
}

static void transfer_kick_handler(struct k_work *work)
{
	ARG_UNUSED(work);
	continue_file_transfer();
}

static int send_transfer_notify(const void *data, uint16_t len)
{
	memset(&transfer_notify_params, 0, sizeof(transfer_notify_params));
	transfer_notify_params.attr = file_transfer_char_attr;
	transfer_notify_params.data = data;
	transfer_notify_params.len = len;
	transfer_notify_params.func = transfer_notify_done;
	transfer_notify_params.user_data = (void *)(uintptr_t)transfer_gen;
	return bt_gatt_notify_cb(current_conn, &transfer_notify_params);
}

/* Push the next slice of `filename_listing` over the filename characteristic.
 * Slice size is current_mtu - 3 (ATT opcode + handle), matching the file-
 * transfer chunk sizing.  Returns 0 when the entire listing has been
 * dispatched and listing_tx_active has been cleared, or the error from the
 * underlying bt_gatt_indicate() call. */
static int send_next_listing_chunk(void)
{
	if (!listing_tx_active)
	{
		return 0;
	}
	if (!current_conn || !filename_char_attr)
	{
		listing_tx_active = false;
		return -ENOTCONN;
	}
	if (listing_tx_offset >= listing_tx_len)
	{
		listing_tx_active = false;
		LOG_INF("file listing transfer complete (%zu bytes)", listing_tx_len);
		return 0;
	}

	size_t max_chunk = (current_mtu > 3U) ? (size_t)(current_mtu - 3U) : 20U;
	size_t remaining = listing_tx_len - listing_tx_offset;
	size_t chunk_len = MIN(max_chunk, remaining);

	int rc = send_indication(current_conn, filename_char_attr,
				 filename_listing + listing_tx_offset,
				 (uint16_t)chunk_len, filename_indication_confirmed);
	if (rc != 0)
	{
		LOG_WRN("file listing chunk indication busy/failed: %d", rc);
		listing_tx_active = false;
		return rc;
	}

	listing_tx_offset += chunk_len;
	return 0;
}

/* While clearMemory is erasing, report an empty catalog instead of blocking
 * the BT RX thread on the log mutex. */
static int build_file_listing(void)
{
	if (juxta_log_busy())
	{
		memcpy(filename_listing, "EOF", 4U);
		return 3;
	}
	return juxta_log_list_files(log_ctx, filename_listing, sizeof(filename_listing));
}

static int send_file_listing(struct bt_conn *conn)
{
	int len = build_file_listing();

	if (len < 0)
	{
		LOG_ERR("file listing failed: %d (buffer too small?)", len);
		return len;
	}

	LOG_INF("file listing (%d bytes): %s", len, filename_listing);

	if (!conn || !filename_char_attr)
	{
		return 0;
	}

	/* Initialise the chunked transmit; send_next_listing_chunk() dispatches
	 * the first slice synchronously, and filename_indication_confirmed
	 * drives every slice thereafter.  The trailing "EOF" produced by
	 * juxta_log_list_files() lands in the final slice, which is what the
	 * iOS client's "buffer contains '|' and 'EOF'" check keys on. */
	listing_tx_len = (size_t)len;
	listing_tx_offset = 0;
	listing_tx_active = true;
	return send_next_listing_chunk();
}

static int start_transfer(const char *name)
{
	if (juxta_log_busy())
	{
		return -EBUSY;
	}

	int rc = juxta_log_find_file(log_ctx, name, &transfer_entry);

	if (rc != 0)
	{
		return rc;
	}

	transfer_gen++;
	atomic_set(&transfer_notify_inflight, 0);
	transfer_offset = 0;
	transfer_eof_pending = false;
	transfer_active = true;
	LOG_INF("transfer start %s payload=%u (notify)", transfer_entry.path,
			juxta_log_transfer_payload_bytes(&transfer_entry));
	return 0;
}

static void finish_transfer_if_drained(void)
{
	if (transfer_eof_pending && atomic_get(&transfer_notify_inflight) == 0)
	{
		transfer_eof_pending = false;
		transfer_active = false;
		LOG_INF("transfer complete");
	}
}

static void continue_file_transfer(void)
{
	size_t max_chunk = MIN(sizeof(transfer_chunk), current_mtu > 3U ? current_mtu - 3U : 20U);

	if (transfer_pumping)
	{
		return;
	}
	transfer_pumping = true;

	while (transfer_active && !transfer_eof_pending && current_conn && file_transfer_char_attr &&
		   atomic_get(&transfer_notify_inflight) < TRANSFER_NOTIFY_DEPTH)
	{
		size_t bytes_read = 0;
		int rc;

		if (juxta_log_busy())
		{
			LOG_WRN("transfer aborted: log format in progress");
			transfer_active = false;
			break;
		}

		rc = juxta_log_read_file_for_transfer(log_ctx, &transfer_entry, transfer_offset,
											  transfer_chunk, max_chunk, &bytes_read);
		if (rc != 0)
		{
			LOG_ERR("transfer read failed: %d", rc);
			transfer_active = false;
			break;
		}

		if (bytes_read == 0U)
		{
			uint32_t payload_len = juxta_log_transfer_payload_bytes(&transfer_entry);

			if (transfer_offset != payload_len)
			{
				LOG_ERR("transfer: stale offset=%u payload_len=%u", transfer_offset, payload_len);
				transfer_active = false;
				break;
			}

			memcpy(transfer_chunk, "EOF", 3);
			rc = send_transfer_notify(transfer_chunk, 3);
			if (rc == -ENOMEM || rc == -EAGAIN)
			{
				break;
			}
			if (rc != 0)
			{
				LOG_WRN("EOF notify failed: %d", rc);
				transfer_active = false;
				break;
			}
			atomic_inc(&transfer_notify_inflight);
			transfer_eof_pending = true;
			break;
		}

		rc = send_transfer_notify(transfer_chunk, (uint16_t)bytes_read);
		if (rc == -ENOMEM || rc == -EAGAIN)
		{
			break;
		}
		if (rc != 0)
		{
			LOG_WRN("transfer notify failed: %d", rc);
			transfer_active = false;
			break;
		}
		atomic_inc(&transfer_notify_inflight);
		transfer_offset += bytes_read;
	}

	transfer_pumping = false;
	finish_transfer_if_drained();

	/* Nothing queued and the stack refused the buffer: try again shortly. */
	if (transfer_active && !transfer_eof_pending && atomic_get(&transfer_notify_inflight) == 0)
	{
		(void)k_work_schedule(&transfer_kick_work, K_MSEC(5));
	}
}

static int apply_gateway_command(const char *json)
{
	struct juxta_settings next = *juxta_settings_get();
	char device_id[JUXTA_DEVICE_ID_LEN];
	uint32_t value;
	bool changed = false;
	bool role_changed = false;
	bool this_loc_valid = false;
	float this_lat = 0.0f;
	float this_lon = 0.0f;

	(void)juxta_ble_get_device_id(device_id);

	{
		double lat_d;
		double lon_d;

		if (extract_f64(json, "latitude", &lat_d) == 0 &&
		    extract_f64(json, "longitude", &lon_d) == 0 && lat_d >= -90.0 &&
		    lat_d <= 90.0 && lon_d >= -180.0 && lon_d <= 180.0)
		{
			this_loc_valid = true;
			this_lat = (float)lat_d;
			this_lon = (float)lon_d;
			next.latitude = this_lat;
			next.longitude = this_lon;
			next.location_valid = 1U;
			changed = true;
			LOG_INF("gateway location lat=%.6f lon=%.6f", lat_d, lon_d);
		}
	}

	if (extract_u32(json, "timestamp", &value) == 0 && value == 0U)
	{
		/* timestamp:0 would mark datetime_synced while juxta_time_is_set()
		 * stays false — sync would enter production with no usable clock. */
		LOG_WRN("gateway timestamp=0 ignored");
	}
	else if (extract_u32(json, "timestamp", &value) == 0)
	{
		/* Always set the clock — needed for file naming and row timestamps. */
		juxta_time_set(value);
		atomic_set(&datetime_synced, 1);
		juxta_rtt_jxs("time_set");
		LOG_INF("gateway timestamp=%u", value);
		/* Notify main.c first so it can flush any deferred lifecycle rows
		 * (shelf_exit, user_connected) that arrived before the clock was set.
		 * Then append the time_set row so the JXS reads chronologically. */
		juxta_ble_datetime_synchronized();
		(void)juxta_log_append_event_loc(log_ctx, &next, device_id, "time_set", value,
						 this_loc_valid, this_lat, this_lon);
	}

	/* After timestamp so the window check can use a clock set in this write. */
	if (extract_u32(json, "deployAt", &value) == 0)
	{
		uint32_t now = juxta_time_now();

		if (value == 0U)
		{
			atomic_set(&deploy_at, 0);
			LOG_INF("deployAt cleared");
		}
		else if (now == 0U || value <= now || value - now > JUXTA_MAX_DEPLOY_DELAY_S)
		{
			LOG_WRN("gateway deployAt=%u rejected (now=%u, max +%u s)", value, now,
				JUXTA_MAX_DEPLOY_DELAY_S);
		}
		else
		{
			atomic_set(&deploy_at, (atomic_val_t)value);
			LOG_INF("deployAt=%u (in %u s)", value, value - now);
		}
	}

	if (extract_bool_true(json, "sendFilenames"))
	{
		(void)send_file_listing(current_conn);
	}

	if (extract_bool_true(json, "clearMemory"))
	{
		/* Always honored — explicit destructive action, not gated by
		 * production_ready.  Deferred onto the system workqueue (see
		 * juxta_ble_clear_memory_requested in main.c): the erase walks
		 * every NOR sector and takes many seconds, far past the BLE
		 * supervision timeout, so running it inline on the BT RX thread
		 * would disconnect the gateway and block every other GATT
		 * write/indication for the duration.  File creation is deferred
		 * to the next data write (ProductionInit "boot" event or first
		 * vitals/scan row), consistent with the init path. */
		LOG_INF("clearMemory: deferring NOR erase to system workqueue");
		juxta_ble_clear_memory_requested();
	}

	if (extract_bool_true(json, "reset"))
	{
		/* Main sees the flag and enter_shelf() drops the link. */
		LOG_INF("reset: entering shelf mode on request");
		juxta_ble_reset_requested();
	}

	if (extract_u32(json, "scanInterval", &value) == 0 && value <= UINT16_MAX)
	{
		if (value > JUXTA_MAX_BLE_INTERVAL_S)
		{
			LOG_WRN("gateway scanInterval=%u clamped to %u", value, JUXTA_MAX_BLE_INTERVAL_S);
			value = JUXTA_MAX_BLE_INTERVAL_S;
		}
		next.scan_interval_s = (uint16_t)value;
		changed = true;
	}
	if (extract_u32(json, "advInterval", &value) == 0 && value <= UINT16_MAX)
	{
		if (value > JUXTA_MAX_BLE_INTERVAL_S)
		{
			LOG_WRN("gateway advInterval=%u clamped to %u", value, JUXTA_MAX_BLE_INTERVAL_S);
			value = JUXTA_MAX_BLE_INTERVAL_S;
		}
		next.adv_interval_s = (uint16_t)value;
		changed = true;
	}

	if (extract_u32(json, "inactivityMultiplier", &value) == 0)
	{
		if (value < JUXTA_DEFAULT_INACTIVITY_MULTIPLIER)
		{
			LOG_WRN("gateway inactivityMultiplier=%u clamped to %u", value,
				JUXTA_DEFAULT_INACTIVITY_MULTIPLIER);
			value = JUXTA_DEFAULT_INACTIVITY_MULTIPLIER;
		}
		else if (value > JUXTA_MAX_INACTIVITY_MULTIPLIER)
		{
			LOG_WRN("gateway inactivityMultiplier=%u clamped to %u", value,
				JUXTA_MAX_INACTIVITY_MULTIPLIER);
			value = JUXTA_MAX_INACTIVITY_MULTIPLIER;
		}
		next.inactivity_multiplier = (uint8_t)value;
		changed = true;
	}
	if (extract_u32(json, "vitalsInterval", &value) == 0 && value > 0U &&
		value <= UINT16_MAX)
	{
		if (value < JUXTA_MIN_VITALS_INTERVAL_S) {
			value = JUXTA_MIN_VITALS_INTERVAL_S;
		}
		next.vitals_interval_s = (uint16_t)value;
		changed = true;
	}
	if (extract_string(json, "subjectId", next.subject_id, sizeof(next.subject_id)) == 0)
	{
		sanitize_csv_text(next.subject_id);
		changed = true;
	}
	if (extract_string(json, "experiment", next.experiment, sizeof(next.experiment)) == 0)
	{
		sanitize_csv_text(next.experiment);
		changed = true;
	}

	{
		bool motion_val;

		if (extract_bool(json, "motionLogging", &motion_val) == 0)
		{
			next.motion_logging = motion_val ? 1U : 0U;
			changed = true;
		}
	}

	{
		bool base_val;
		uint8_t prev_base = juxta_settings_get()->is_basestation;

		if (extract_bool(json, "isBaseStation", &base_val) == 0)
		{
			next.is_basestation = base_val ? 1U : 0U;
			if (next.is_basestation != prev_base) {
				/* Identity change: always erase NOR (even if JSON omitted clearMemory). */
				LOG_INF("isBaseStation %u→%u — clearMemory + rename",
					(unsigned int)prev_base, (unsigned int)next.is_basestation);
				juxta_ble_clear_memory_requested();
				role_changed = true;
				changed = true;
			}
		}
	}

	if (changed)
	{
		int rc = juxta_settings_update(&next);

		if (rc != 0)
		{
			return rc;
		}
		const struct juxta_settings *a = juxta_settings_get();

		LOG_INF("gateway settings saved: scan=%u adv=%u vitals=%u inactivity_multiplier=%u "
				"motion_logging=%u base=%u subject=\"%s\" experiment=\"%s\" loc_valid=%u",
				a->scan_interval_s, a->adv_interval_s, a->vitals_interval_s,
				(unsigned int)a->inactivity_multiplier,
				(unsigned int)a->motion_logging, (unsigned int)a->is_basestation,
				a->subject_id, a->experiment,
				(unsigned int)a->location_valid);
		if (role_changed) {
			juxta_ble_role_changed();
			(void)juxta_ble_get_device_id(device_id);
		}
		if (production_ready)
		{
			(void)juxta_log_append_event(log_ctx, a, device_id, "settings_changed",
						     juxta_time_now());
			juxta_rtt_jxs("settings_changed");
		}
		juxta_ble_timing_update_trigger();
	}

	return 0;
}

/* Gateway JSON is applied from the system workqueue, never inline on the BT
 * RX thread: apply_gateway_command() can block on settings_save_one() (NVS)
 * and juxta_log_append_event() (NOR write behind a K_FOREVER mutex), the same
 * class of stall already avoided for clearMemory. */
static struct k_work gateway_work;

static void gateway_work_handler(struct k_work *work)
{
	ARG_UNUSED(work);

	int rc = apply_gateway_command(gateway_command);

	if (rc != 0)
	{
		LOG_ERR("gateway command failed: %d", rc);
	}
}

static ssize_t write_gateway_char(struct bt_conn *conn, const struct bt_gatt_attr *attr,
								  const void *buf, uint16_t len, uint16_t offset, uint8_t flags)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(attr);
	ARG_UNUSED(flags);

	if (offset + len >= sizeof(gateway_command))
	{
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
	}

	/* Previous command still being applied — don't corrupt its buffer.
	 * Companions write sequentially, so this only rejects abuse. */
	if (k_work_busy_get(&gateway_work) != 0)
	{
		LOG_WRN("gateway write while previous command pending");
		return BT_GATT_ERR(BT_ATT_ERR_UNLIKELY);
	}

	memcpy(gateway_command + offset, buf, len);
	gateway_command[offset + len] = '\0';

	(void)k_work_submit(&gateway_work);
	return len;
}

static ssize_t read_filename_char(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
								  uint16_t len, uint16_t offset)
{
	ARG_UNUSED(attr);

	int listing_len = build_file_listing();
	if (listing_len < 0)
	{
		return BT_GATT_ERR(BT_ATT_ERR_UNLIKELY);
	}

	return bt_gatt_attr_read(conn, attr, buf, len, offset, filename_listing,
							 (uint16_t)listing_len);
}

static ssize_t write_filename_char(struct bt_conn *conn, const struct bt_gatt_attr *attr,
								   const void *buf, uint16_t len, uint16_t offset, uint8_t flags)
{
	ARG_UNUSED(attr);
	ARG_UNUSED(flags);

	if (offset != 0U || len >= sizeof(filename_write))
	{
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
	}

	memcpy(filename_write, buf, len);
	filename_write[len] = '\0';

	if (strcmp(filename_write, "LIST") == 0 || strcmp(filename_write, "FILENAMES") == 0)
	{
		int rc = send_file_listing(conn);
		return rc == 0 ? len : BT_GATT_ERR(BT_ATT_ERR_UNLIKELY);
	}

	int rc = start_transfer(filename_write);
	if (rc != 0)
	{
		LOG_WRN("file not found for transfer: %s", filename_write);
		return BT_GATT_ERR(BT_ATT_ERR_ATTRIBUTE_NOT_FOUND);
	}

	continue_file_transfer();
	return len;
}

static ssize_t read_file_transfer_char(struct bt_conn *conn, const struct bt_gatt_attr *attr,
									   void *buf, uint16_t len, uint16_t offset)
{
	ARG_UNUSED(attr);

	if (!transfer_active)
	{
		return 0;
	}

	size_t bytes_read = 0;
	int rc = juxta_log_read_file_for_transfer(log_ctx, &transfer_entry, offset, buf, len,
											  &bytes_read);
	if (rc != 0)
	{
		return BT_GATT_ERR(BT_ATT_ERR_UNLIKELY);
	}
	return (ssize_t)bytes_read;
}

static void file_transfer_ccc_changed(const struct bt_gatt_attr *attr, uint16_t value)
{
	ARG_UNUSED(attr);
	LOG_INF("file transfer notifications %s", value == BT_GATT_CCC_NOTIFY ? "enabled" : "off");
}

static void filename_ccc_changed(const struct bt_gatt_attr *attr, uint16_t value)
{
	ARG_UNUSED(attr);
	LOG_INF("filename indications %s", value == BT_GATT_CCC_INDICATE ? "enabled" : "off");
}

BT_GATT_SERVICE_DEFINE(juxta_hublink_svc, BT_GATT_PRIMARY_SERVICE(BT_UUID_JUXTA_HUBLINK_SERVICE),
					   BT_GATT_CHARACTERISTIC(BT_UUID_JUXTA_NODE_CHAR, BT_GATT_CHRC_READ,
											  BT_GATT_PERM_READ, read_node_char, NULL, NULL),
					   BT_GATT_CHARACTERISTIC(BT_UUID_JUXTA_GATEWAY_CHAR,
											  BT_GATT_CHRC_WRITE | BT_GATT_CHRC_WRITE_WITHOUT_RESP,
											  BT_GATT_PERM_WRITE, NULL, write_gateway_char, NULL),
					   BT_GATT_CHARACTERISTIC(BT_UUID_JUXTA_FILENAME_CHAR,
											  BT_GATT_CHRC_READ | BT_GATT_CHRC_WRITE |
												  BT_GATT_CHRC_INDICATE,
											  BT_GATT_PERM_READ | BT_GATT_PERM_WRITE,
											  read_filename_char, write_filename_char, NULL),
					   BT_GATT_CCC(filename_ccc_changed, BT_GATT_PERM_READ | BT_GATT_PERM_WRITE),
					   BT_GATT_CHARACTERISTIC(BT_UUID_JUXTA_FILE_TRANSFER_CHAR,
											  BT_GATT_CHRC_READ | BT_GATT_CHRC_NOTIFY,
											  BT_GATT_PERM_READ, read_file_transfer_char, NULL,
											  NULL),
					   BT_GATT_CCC(file_transfer_ccc_changed,
								   BT_GATT_PERM_READ | BT_GATT_PERM_WRITE));

int juxta_ble_service_init(struct juxta_log_context *ctx)
{
	log_ctx = ctx;
	k_work_init(&gateway_work, gateway_work_handler);
	k_work_init_delayable(&transfer_kick_work, transfer_kick_handler);
	filename_char_attr = bt_gatt_find_by_uuid(juxta_hublink_svc.attrs,
											  juxta_hublink_svc.attr_count,
											  BT_UUID_JUXTA_FILENAME_CHAR);
	file_transfer_char_attr = bt_gatt_find_by_uuid(juxta_hublink_svc.attrs,
												   juxta_hublink_svc.attr_count,
												   BT_UUID_JUXTA_FILE_TRANSFER_CHAR);
	if (!filename_char_attr || !file_transfer_char_attr)
	{
		return -ENOENT;
	}

	LOG_INF("Hublink service ready");
	return 0;
}

static void mtu_exchange_cb(struct bt_conn *conn, uint8_t err,
							struct bt_gatt_exchange_params *params)
{
	ARG_UNUSED(params);

	if (err != 0U)
	{
		LOG_WRN("MTU exchange failed: %u", err);
	}
	else
	{
		current_mtu = bt_gatt_get_mtu(conn);
		LOG_INF("MTU exchanged: %u bytes (chunk size: %u)",
				current_mtu, (uint16_t)(current_mtu > 3U ? current_mtu - 3U : 20U));
	}
}

static struct bt_gatt_exchange_params mtu_exchange_params = {
	.func = mtu_exchange_cb,
};

/* Preferred connection parameters:
 *   interval 30-50 ms  — good balance of latency and power
 *   slave latency 0    — peripheral responds every event (needed for indications)
 *   supervision 4000ms — generous timeout; prevents spurious 0x08 disconnects
 *                        during long NOR flash erase operations (~3.5 s observed) */
/* BT_LE_CONN_PARAM expands to a compound literal and cannot be used as a
 * static initializer — initialize the struct fields directly instead. */
static const struct bt_le_conn_param hublink_conn_params = {
	.interval_min = 24U, /* 24 * 1.25 ms = 30 ms */
	.interval_max = 40U, /* 40 * 1.25 ms = 50 ms */
	.latency = 0U,		 /* no slave latency */
	.timeout = 400U,	 /* 400 * 10 ms = 4000 ms supervision timeout */
};

void juxta_ble_connection_established(struct bt_conn *conn)
{
	current_conn = bt_conn_ref(conn);
	current_mtu = bt_gatt_get_mtu(conn);
	connected = true;
	LOG_INF("Hublink connected mtu=%u", current_mtu);

	/* Initiate MTU exchange — with CONFIG_BT_L2CAP_TX_MTU=247 we can push
	 * up to 244-byte indication payloads, drastically reducing packet count
	 * during file transfers and lowering supervision-timeout exposure. */
	(void)bt_gatt_exchange_mtu(conn, &mtu_exchange_params);

	/* Request longer supervision timeout and moderate connection interval.
	 * The central (iOS) may accept or ignore this; we log the result via
	 * the standard on_disconnected reason code. */
	int err = bt_conn_le_param_update(conn, &hublink_conn_params);
	if (err != 0)
	{
		LOG_WRN("Connection param update request failed: %d", err);
	}
}

void juxta_ble_disconnect(void)
{
	struct bt_conn *conn;
	int err;

	conn = current_conn;
	if (conn == NULL)
	{
		return;
	}

	/* Extra ref: the disconnect callback unrefs current_conn, and
	 * bt_conn_disconnect can yield before it returns. */
	bt_conn_ref(conn);
	err = bt_conn_disconnect(conn, BT_HCI_ERR_REMOTE_USER_TERM_CONN);
	bt_conn_unref(conn);
	if (err != 0 && err != -ENOTCONN)
	{
		LOG_WRN("bt_conn_disconnect (%d)", err);
	}
}

void juxta_ble_connection_terminated(void)
{
	if (current_conn)
	{
		bt_conn_unref(current_conn);
		current_conn = NULL;
	}
	connected = false;
	transfer_eof_pending = false;
	transfer_active = false;
	indication_pending = false;
	/* Drop any half-streamed listing; the iOS client also resets its
	 * accumulation buffer on disconnect, so a fresh session always starts
	 * from an empty state on both sides. */
	listing_tx_active = false;
	listing_tx_len = 0;
	listing_tx_offset = 0;
}

int juxta_ble_get_status(uint16_t *mtu, bool *is_connected, bool *is_transfer_active)
{
	if (mtu)
	{
		*mtu = current_mtu;
	}
	if (is_connected)
	{
		*is_connected = connected;
	}
	if (is_transfer_active)
	{
		*is_transfer_active = transfer_active;
	}
	return 0;
}
