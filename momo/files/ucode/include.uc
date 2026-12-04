import { readfile, writefile, popen } from 'fs';

export function get_paths() {
	let result = {};
	const process = popen('. /etc/momo/scripts/include.sh && get_paths');
	if (process) {
		result = json(process);
		process.close();
	}
	return result;
};

export function uci_bool(obj) {
	return obj == null ? null : obj == '1';
};

export function uci_int(obj) {
	return obj == null ? null : int(obj);
};

export function uci_array(obj) {
	if (obj == null) {
		return [];
	}
	if (type(obj) == 'array') {
		return uniq(obj);
	}
	return [obj];
};

export function merge(target, ...sources) {
	for (let source in sources) {
		if (type(source) != 'object') {
			continue;
		}
		for (let key in keys(source)) {
			const target_value = target[key];
			const target_value_type = type(target_value);
			const source_value = source[key];
			const source_value_type = type(source_value);
			if (target_value_type === 'object' && source_value_type === 'object') {
				target[key] = merge(target_value, source_value);
			} else {
				target[key] = source[key];
			}
		}
	}
	return target;
};

export function merge_exists(target, ...sources) {
	for (let source in sources) {
		if (type(source) != 'object') {
			continue;
		}
		for (let key in keys(source)) {
			if (exists(target, key)) {
				const target_value = target[key];
				const target_value_type = type(target_value);
				const source_value = source[key];
				const source_value_type = type(source_value);
				if (target_value_type === 'object' && source_value_type === 'object') {
					target[key] = merge_exists(target_value, source_value);
				} else {
					target[key] = source[key];
				}
			}
		}
	}
	return target;
};

export function trim_all(obj) {
	if (obj == null) {
		return null;
	}
	if (type(obj) == 'string') {
		if (length(obj) == 0) {
			return null;
		}
		return obj;
	}
	if (type(obj) == 'array') {
		if (length(obj) == 0) {
			return null;
		}
		return obj;
	}
	if (type(obj) == 'object') {
		const obj_keys = keys(obj);
		for (let key in obj_keys) {
			obj[key] = trim_all(obj[key]);
			if (obj[key] == null) {
				delete obj[key];
			}
		}
		if (length(keys(obj)) == 0) {
			return null;
		}
		return obj;
	}
	return obj;
};

export function get_cgroups_version() {
	return system('mount | grep -q -w "^cgroup"') == 0 ? 1 : 2;
};

export function get_users() {
	return map(split(readfile('/etc/passwd'), '\n'), (x) => split(x, ':')[0]);
};

export function get_groups() {
	return map(split(readfile('/etc/group'), '\n'), (x) => split(x, ':')[0]);
};

export function get_cgroups() {
	const result = [];
	if (get_cgroups_version() == 2) {
		const cgroup_path = '/sys/fs/cgroup/';
		const process = popen(`find ${cgroup_path} -type d -mindepth 1`);
		if (process) {
			for (let line = process.read('line'); length(line); line = process.read('line')) {
				push(result, substr(trim(line), length(cgroup_path)));
			}
			process.close();
		}
	}
	return result;
};

export function resolve_fake_ip_server(profile, tag) {
	const servers = type(profile?.dns?.servers) == 'array' ? profile.dns.servers : [];
	if (tag != null && tag != '') {
		for (let server in servers) {
			if (type(server) == 'object' && server['tag'] == tag) {
				return server;
			}
		}
	}
	for (let server in servers) {
		if (type(server) == 'object' && server['type'] == 'fakeip') {
			return server;
		}
	}
	return null;
};

export function migrate_profile(profile) {
	if (type(profile) != 'object') {
		return profile;
	}
	if (type(profile.route?.rule_set) == 'array') {
		const empty_direct_tags = {};
		for (let outbound in (type(profile.outbounds) == 'array' ? profile.outbounds : [])) {
			if (type(outbound) != 'object' || outbound.type != 'direct' || type(outbound.tag) != 'string' || outbound.tag == '') {
				continue;
			}
			let has_extra = false;
			for (let k in keys(outbound)) {
				if (k != 'type' && k != 'tag') {
					has_extra = true;
					break;
				}
			}
			if (!has_extra) {
				empty_direct_tags[outbound.tag] = true;
			}
		}
		for (let rule_set in profile.route.rule_set) {
			if (type(rule_set) != 'object' || rule_set.type != 'remote' || rule_set.download_detour == null) {
				continue;
			}
			if (rule_set.http_client == null && rule_set.download_detour != '' && !empty_direct_tags[rule_set.download_detour]) {
				rule_set.http_client = { detour: rule_set.download_detour };
			}
			delete rule_set.download_detour;
		}
	}
	return profile;
};

export function load_profile() {
	const path = getenv('MOMO_RUN_PROFILE_PATH') || get_paths().run_profile_path;
	return json(readfile(path));
};

export function save_profile(obj) {
	const paths = get_paths();
	return writefile(paths.run_profile_path, obj);
};