// One pass of the MiWRT app service. miwrt-hubd runs it every 30 seconds, from
// the copy it compiled in /tmp/miwrt when that is current, else from here.
import * as hub from 'miwrt.hub';
import * as extras from 'miwrt.extras';
import * as power from 'miwrt.power';
import * as tunnel from 'miwrt.tunnel';

hub.tick();
hub.password_tick();
extras.guest_expire();
extras.wifi_schedule_tick();
extras.iot_watch_tick();
extras.services_tick();
extras.health_tick();
extras.published_key_tick();
power.energy_tick();
try { tunnel.tick(); } catch (e) { warn(`tunnel: ${e}\n`); }
