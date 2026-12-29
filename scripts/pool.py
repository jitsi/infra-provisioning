#!/usr/bin/env python3
''' helper tool to interact with jitsi oracle instance pools'''

import sys
from typing import Tuple
import time
import concurrent
from concurrent.futures import ThreadPoolExecutor
import pprint
import click
import oci
import hcvlib
import oci_capacity

# a placement with no fault domains listed lets OCI use any of the three
ALL_FAULT_DOMAINS = ['FAULT-DOMAIN-1', 'FAULT-DOMAIN-2', 'FAULT-DOMAIN-3']

def init_click_context(ctx: click.Context, environment: str, role: str, pool: str, oracle_regions: str, inactive: bool, debug: bool):
    '''
    initialize the context object
    \b
    ctx.obj['OCI_COMP']     OCI Compute client per region (dict)
    ctx.obj['OCI_MGMT']     OCI ComputeManagement clients per region (dict)
    ctx.obj['POOLS']        per region {} containing [{instance_pool/[instance]/role}]
    ctx.obj['ENVIRONMENT']  jitsi environment
    ctx.obj['FILTER']       pool filters
    '''
    ctx.ensure_object(dict)
    ctx.obj['OCI_COMP'] = {}
    ctx.obj['OCI_MGMT'] = {}
    ctx.obj['POOLS'] = {}
    ctx.obj['ENVIRONMENT'] = environment
    ctx.obj['FILTER'] = {}
    ctx.obj['FILTER']['ROLE'] = role
    ctx.obj['FILTER']['POOL'] = pool
    ctx.obj['INACTIVE'] = inactive 
    ctx.obj['DEBUG'] = debug

    if ctx.obj['DEBUG']:
        click.echo("## DEBUG: create an oracle ComputeManagementClient for each region in OCI")
    oci_config = oci.config.from_file()
    ctx.obj['OCI_CONFIG'] = oci_config

    if oracle_regions:
        regions = oracle_regions.split(',')
    else:
        regions = hcvlib.oracle_regions()
    for region in regions:
        compute_client = oci.core.ComputeClient(oci_config)
        compute_client.base_client.set_region(region)
        ctx.obj['OCI_COMP'][region] = compute_client
        compute_management_client = oci.core.ComputeManagementClient(oci_config)
        compute_management_client.base_client.set_region(region)
        ctx.obj['OCI_MGMT'][region] = compute_management_client

    if ctx.obj['DEBUG']:
        click.echo("## DEBUG: create a retry strategy for oracle calls to prevent fails during SCALING")
    checker_container=oci.retry.retry_checkers.RetryCheckerContainer(checkers=[oci.retry.retry_checkers.TimeoutConnectionAndServiceErrorRetryChecker()])
    ctx.obj['RETRY_STRATEGY'] = oci.retry.retry.ExponentialBackOffWithDecorrelatedJitterRetryStrategy(
        base_sleep_time_seconds=20,
        exponent_growth_factor=2,
        max_wait_between_calls_seconds=180,
        checker_container=checker_container
    )

def pool_selected(ctx: click.Context, pool):
    '''whether the pool or role filter selects this pool; unlike filter_pools this prints nothing'''
    if ctx.obj['FILTER']['POOL']:
        return pool.id == ctx.obj['FILTER']['POOL']
    if not ctx.obj['FILTER']['ROLE']:
        return True
    tags = (pool.defined_tags or {}).get('jitsi', {})
    return ctx.obj['FILTER']['ROLE'] == (tags['role'] if 'role' in tags else tags.get('shard-role'))

def check_pool_state(ctx: click.Context, pool):
    if pool.lifecycle_state not in ('RUNNING', 'SCALING') and not ctx.obj['INACTIVE']:
        if ctx.obj['DEBUG']:
            click.echo(f"## DEBUG: skipped loading an inactive instance pool: {pool.display_name} {pool.lifecycle_state}")
        return False
    if pool.lifecycle_state != 'RUNNING':
        # a pool of another role that happens to be scaling must not hold up,
        # or time out, a wait on the pools this run is working on
        if pool_selected(ctx, pool):
            if ctx.obj['DEBUG']:
                click.echo(f"## DEBUG: flagged ALL_POOLS_RUNNING as false")
            ctx.obj['ALL_POOLS_RUNNING'] = False
            ctx.obj['POOLS_NOT_RUNNING'].append(f"{pool.display_name} is {pool.lifecycle_state}")
        return False

    return True

def get_pool_role(pool):
    if 'role' in pool.defined_tags['jitsi']:
        return pool.defined_tags['jitsi']['role']
    elif 'shard-role' in pool.defined_tags['jitsi']:
        return pool.defined_tags['jitsi']['shard-role']
    else:
        return False

def filter_pools(ctx: click.Context, region, pool):
    if 'jitsi' not in pool.defined_tags:
        click.echo(f"## WARN: skipped loading a pool missing the jitsi tag namespace: {region} {pool.display_name}", err=True)
        return False
    if 'Name' not in pool.defined_tags['jitsi']:
        click.echo(f"## WARN: skipped loading a pool missing the jitsi.Name tag: {region} {pool.display_name}", err=True)
        return False
    pool_role = get_pool_role(pool)
    if not pool_role:
        click.echo(f"## WARN: skipped loading a pool missing jitsi.role and jitsi.shard-role tags: {region} {pool.display_name}", err=True)
        return False
    if ctx.obj['FILTER']['ROLE'] and ctx.obj['FILTER']['ROLE'] != pool_role:
        return False

    return True

def load_instance_pools(ctx: click.Context):
    '''load instance pools to 'POOLS' in the context in an environment based on filters'''
    env_compartment = hcvlib.get_oracle_compartment_by_environment(ctx.obj['ENVIRONMENT'])
    ctx.obj['ALL_POOLS_RUNNING'] = True
    ctx.obj['POOLS_NOT_RUNNING'] = []

    skip_filter_pools = False
    for region in ctx.obj['OCI_MGMT'].keys():
        filtered_region_instance_pools = []
        compute_management_client = ctx.obj['OCI_MGMT'][region]
        if (ctx.obj['FILTER']['POOL']):
            pool = compute_management_client.get_instance_pool(ctx.obj['FILTER']['POOL']).data
            region_pools = [pool]
            skip_filter_pools = True
        else:
            region_pools = compute_management_client.list_instance_pools(env_compartment.id).data
        for pool in region_pools:
            if ctx.obj['DEBUG']:
                click.echo(f"## DEBUG: {region} loading pool:")
                pprint.pprint(pool)
            if check_pool_state(ctx, pool) and (skip_filter_pools or filter_pools(ctx, region, pool)):
                if ctx.obj['DEBUG']:
                    click.echo(f"## DEBUG: pool {pool.id} passed checks and filters and added to list for region {region}")
                # get_instance_pool contains more data than list_instance_pools
                actual_pool = compute_management_client.get_instance_pool(pool.id).data
                pool_instances = compute_management_client \
                    .list_instance_pool_instances(env_compartment.id, instance_pool_id=actual_pool.id).data
                lb_ocids = []
                for lb in actual_pool.load_balancers:
                    lb_ocids.append(compute_management_client \
                        .get_instance_pool_load_balancer_attachment(actual_pool.id, lb.id).data.load_balancer_id)
                filtered_region_instance_pools.append({
                    'instance_pool': actual_pool,
                    'instances': pool_instances,
                    'pool_role': get_pool_role(pool),
                    'load_balancer_ocids': lb_ocids,
            })
            else:
                continue
                
        ctx.obj['POOLS'][region] = filtered_region_instance_pools

def list_instance_pools(ctx: click.Context):
    '''pretty print summary info for loaded instance pools'''
    for region in ctx.obj['POOLS'].keys():
        if len(ctx.obj['POOLS'][region]) < 1:
            continue
        for pool in ctx.obj['POOLS'][region]:
            pprint.pprint({
                'name': pool['instance_pool'].defined_tags['jitsi']['Name'],
                'region': region,
                'size': pool['instance_pool'].size,
                'state': pool['instance_pool'].lifecycle_state,
                'ocid': pool['instance_pool'].id,
                'role': pool['pool_role'],
                'instances': [{'ocid': i.id, 'name': i.display_name, 'time_created': i.time_created} for i in pool['instances']]
            })

def pools_not_ready(ctx: click.Context):
    '''
    describe each selected pool that is not ready, as of the last load: not
    RUNNING, or RUNNING with fewer running instances than its size

    The instance count is checked as well as the state so that the answer does
    not depend on which state OCI reports for a pool that cannot launch.
    '''
    waiting = list(ctx.obj['POOLS_NOT_RUNNING'])
    for region in ctx.obj['POOLS'].keys():
        for pool in ctx.obj['POOLS'][region]:
            running = len([i for i in pool['instances'] if i.state == 'Running'])
            size = pool['instance_pool'].size
            if running < size:
                waiting.append(f"{pool['instance_pool'].display_name} has {running} of {size} instances running")
    return waiting

def ready_to_double(ctx: click.Context) -> bool:
    '''
    whether doubling can start from the state the pools were loaded in: the
    filters select at least one pool, and every selected pool is RUNNING with
    all of its instances running; prints what is wrong and returns False if not

    A pool that is not RUNNING is not loaded, so a double would skip it and
    resize the others. A pool below its size needs more new instances than its
    size to double, which is all the capacity check counts, and the wait after
    the resize would time out on it.
    '''
    problems = pools_not_ready(ctx)
    if not problems and not any(ctx.obj['POOLS'].values()):
        problems = ['the ROLE / INSTANCE_POOL_ID / ORACLE_REGIONS filters select no active instance pool']
    if problems:
        click.echo("## ERROR: the instance pools are not in a state to double from:")
        for problem in problems:
            click.echo(f"##   {problem}")
    return not problems

def wait_for_running_pools(ctx: click.Context) -> bool:
    '''
    check instance pools every 10 seconds until they are all RUNNING at their
    full size; returns False if that takes more than WAIT_TIMEOUT minutes

    A pool that OCI has no host capacity for never gets there, so without the
    timeout the caller would wait for as long as the shortage lasts.
    '''
    timeout_minutes = float(ctx.obj.get('WAIT_TIMEOUT', 20))
    click.echo(f"## waiting up to {timeout_minutes:g} minutes for all pools to be running...")
    deadline = time.monotonic() + 60 * timeout_minutes
    while True:
        load_instance_pools(ctx)
        waiting = pools_not_ready(ctx)
        if not waiting:
            click.echo("## all instance pools are now RUNNING at full size")
            return True
        if time.monotonic() >= deadline:
            click.echo(f"## ERROR: gave up after {timeout_minutes:g} minutes, these pools are still not ready:")
            for pool in waiting:
                click.echo(f"##   {pool}")
            click.echo("## pools that did resize keep their new size; read the pool inventory before running this again")
            return False
        click.echo(f"## {len(waiting)} pool(s) not ready, checking again in 10 seconds: {'; '.join(waiting)}")
        time.sleep(10)

def pool_launch_shape(ctx: click.Context, region: str, instance_pool):
    '''the (shape, ocpus, memory_in_gbs) a pool launches, from its instance configuration; ocpus and memory are None for a fixed shape'''
    configuration = ctx.obj['OCI_MGMT'][region].get_instance_configuration(instance_pool.instance_configuration_id).data
    launch_details = configuration.instance_details.launch_details
    shape_config = launch_details.shape_config
    if shape_config is None:
        return launch_details.shape, None, None
    return launch_details.shape, shape_config.ocpus, shape_config.memory_in_gbs

def pool_capacity(ctx: click.Context, region: str, instance_pool, shape: str, ocpus, memory_in_gbs):
    '''
    how many more instances of a shape OCI can place where a pool may launch

    returns (available, detail): the count summed over the fault domains of
    every placement of the pool, and a string with the count per fault domain;
    available is None when OCI reports a fault domain as available without a
    count, as some tenancies do

    The sum is the most the pool could get. A pool spread over several
    availability domains balances its instances across them, so it can still
    come up short when one of them is empty and the others have room.
    '''
    available = 0
    counted = True
    detail = []
    for placement in instance_pool.placement_configurations:
        capacity = oci_capacity.capacity_report(
            ctx.obj['OCI_COMP'][region], instance_pool.compartment_id, placement.availability_domain,
            placement.fault_domains or ALL_FAULT_DOMAINS, shape, ocpus, memory_in_gbs,
            retry_strategy=ctx.obj['RETRY_STRATEGY'])
        cells = []
        for fd, info in sorted(capacity.items()):
            name = fd.replace('FAULT-DOMAIN-', 'FD')
            if info['status'] != 'AVAILABLE':
                cells.append(f"{name}={info['status'].lower()}")
            elif info['available_count'] is None:
                counted = False
                cells.append(f"{name}=available")
            else:
                available += info['available_count']
                cells.append(f"{name}={info['available_count']}")
        detail.append(f"{placement.availability_domain.split(':')[-1]}: {' '.join(cells)}")
    return (available if counted else None), '; '.join(detail)

def check_capacity(ctx: click.Context) -> bool:
    '''
    check that OCI has the host capacity for every loaded pool to double

    Doubling adds as many instances as the pool has now. A pool passes when
    OCI can place that many plus CAPACITY_HEADROOM more: capacity is shared
    with every other tenant, so what a report shows can be gone by the time
    the pool launches. Prints one line per pool and returns False if any pool
    is short. Changes nothing.

    Only a report that shows a shortage fails a pool. A report that cannot be
    read (the caller may not create capacity reports), or one that gives no
    count, is printed and passes.
    '''
    headroom = int(ctx.obj.get('CAPACITY_HEADROOM', 2))
    all_ok = True
    for region in ctx.obj['POOLS'].keys():
        for pool in ctx.obj['POOLS'][region]:
            instance_pool = pool['instance_pool']
            needed = instance_pool.size
            try:
                shape, ocpus, memory_in_gbs = pool_launch_shape(ctx, region, instance_pool)
                available, detail = pool_capacity(ctx, region, instance_pool, shape, ocpus, memory_in_gbs)
            except oci.exceptions.ServiceError as err:
                click.echo(f"## capacity: {region} {instance_pool.display_name}: not checked, {err.status} {err.code}: {err.message}")
                continue
            size = '' if ocpus is None and memory_in_gbs is None else ' %gx%gGB' % (ocpus or 0, memory_in_gbs or 0)
            if available is None:
                click.echo(f"## capacity: {region} {instance_pool.display_name}: {shape}{size}, "
                           f"needs {needed} + {headroom} headroom, OCI gave no count ({detail}): ok")
                continue
            verdict = 'ok' if available >= needed + headroom else 'SHORT'
            click.echo(f"## capacity: {region} {instance_pool.display_name}: {shape}{size}, "
                       f"needs {needed} + {headroom} headroom, {available} available ({detail}): {verdict}")
            if verdict != 'ok':
                all_ok = False
    return all_ok

def double_instance_pools(ctx: click.Context):
    '''double the size of all instance pools in the context via automated scaling'''
    for region in ctx.obj['POOLS'].keys():
        for pool in ctx.obj['POOLS'][region]:
            click.echo(f"## doubling size of pool in {region}: {pool['instance_pool'].defined_tags['jitsi']['Name']}")
            instance_pool_details = oci.core.models.UpdateInstancePoolDetails(size=2*pool['instance_pool'].size)
            compute_management_client = ctx.obj['OCI_MGMT'][region]

            updated_pool = compute_management_client.update_instance_pool(
                instance_pool_id=pool['instance_pool'].id,
                update_instance_pool_details=instance_pool_details,
                retry_strategy=ctx.obj['RETRY_STRATEGY'],
            )
            if ctx.obj['DEBUG']:
                click.echo(f"## DEBUG: updated pool info: {updated_pool.data}")
    if ctx.obj['WAIT']:
        return wait_for_running_pools(ctx)
    return True

def halve_pool_instances_in_region(ctx: click.Context, region: str) -> Tuple[str, bool]:
    '''halve the size of instance pools in a region'''
    if len(ctx.obj['POOLS'][region]) < 1:
        if ctx.obj['DEBUG'] and not ctx.obj['IP_ONLY']:
            click.echo(f"## DEBUG: skipping scale down in {region} (no instance pools)")
    compute_management_client = ctx.obj['OCI_MGMT'][region]
    for pool in ctx.obj['POOLS'][region]:
        pool_name = pool['instance_pool'].defined_tags['jitsi']['Name']
        running_instances = [{'ocid': i.id, 'time_created': i.time_created, } for i in pool['instances'] if i.state == 'Running']
        if len(running_instances) <= int(ctx.obj['MINIMUM_POOL_SIZE']):
            if not ctx.obj['IP_ONLY'] or ctx.obj['DEBUG']:
                click.echo(f"## skipped halving pool in {region}: {pool_name} (pool has {len(running_instances)} " +
                           f"running instances and minimum size is {int(ctx.obj['MINIMUM_POOL_SIZE'])})")
            continue
        floor_half_running = len(running_instances)//2 
        max_detachable = len(running_instances) - int(ctx.obj['MINIMUM_POOL_SIZE'])
        detach_int = min(floor_half_running, max_detachable) 
        if not ctx.obj['IP_ONLY']:
            click.echo(f"## detaching {detach_int} of {len(running_instances)} instances from pool {pool_name}...")
        ordered_instances = sorted(pool['instances'], key=lambda x: x.time_created)
        for i in range(detach_int):
            instance_details = oci.core.models.DetachInstancePoolInstanceDetails(
                instance_id=ordered_instances[i].id,
                is_auto_terminate=True,
                is_decrement_size=True,
            )
            if ctx.obj['IP_ONLY']:
                instance = ctx.obj['OCI_COMP'][region].get_instance(instance_id=ordered_instances[i].id)
                ctx.obj['IP_HITLIST'].append(instance.data.freeform_tags['private_ip'])
            if not ctx.obj['IP_ONLY']:
                click.echo(f"## {pool_name} [{i+1}/{detach_int}]: detaching {ordered_instances[i].id}")
                try:
                    compute_management_client.detach_instance_pool_instance(
                        instance_pool_id=pool['instance_pool'].id,
                        detach_instance_pool_instance_details=instance_details,
                        retry_strategy=ctx.obj['RETRY_STRATEGY'],
                    )
                except oci.exceptions.TransientServiceError as transient_error:
                    click.echo(f"## {pool_name} [{i+1}/{detach_int}]: FAILED detach instance: {ordered_instances[i].id}:\n{transient_error}")
                    return(region, False)
                click.echo(f"## {pool_name} [{i+1}/{detach_int}]: successfully detached instance")
    return (region, True)

def halve_instance_pools(ctx: click.Context):
    '''halve the size of all instance pools in the context by detaching/deleting the oldest instances'''
    if not ctx.obj['IP_ONLY'] or ctx.obj['DEBUG']:
        click.echo(f"## pool.py: halving instance pools for role {ctx.obj['FILTER']['ROLE']} in {ctx.obj['ENVIRONMENT']}")
    regions = ctx.obj['POOLS'].keys()
    all_detached = True
    with ThreadPoolExecutor(max_workers=len(regions)) as executor:
        future_results = { executor.submit(halve_pool_instances_in_region, ctx, region) for region in regions }
        for future in concurrent.futures.as_completed(future_results):
            data = future.result()
            if ctx.obj['DEBUG']:
                click.echo(f"## DEBUG: half_pool_instances_in_region result: {data}")
            if not data[1]:
                all_detached = False
                if not ctx.obj['IP_ONLY'] or ctx.obj['DEBUG']:
                    click.echo(f"## failed halve_instance_pools for at least one pool in region: {data[0]}")
    all_running = True
    if ctx.obj['WAIT']:
        all_running = wait_for_running_pools(ctx)
    if ctx.obj['IP_ONLY']:
        click.echo(f"{' '.join(ctx.obj['IP_HITLIST'])}")
    return all_detached and all_running

def wait_for_lb_health(ctx: click.Context):
    '''load all load balancers associated with all pools and returns True if healthy and False if the check times out'''

    click.echo(f"## checking health of load balancers for {ctx.obj['FILTER']['ROLE']} role, with a timeout of {ctx.obj['HEALTH_TIMEOUT']} minutes")
    start_time = time.monotonic()
    tries = 0
    load_balancer_client = oci.load_balancer.LoadBalancerClient(ctx.obj['OCI_CONFIG'])

    while time.monotonic() - start_time < 60 * float(ctx.obj['HEALTH_TIMEOUT']):
        all_healthy = True
        for region in ctx.obj['POOLS'].keys():
            load_balancer_client.base_client.set_region(region)
            for pool in ctx.obj['POOLS'][region]:
                for lb_ocid in pool['load_balancer_ocids']:
                    load_balancer_health = load_balancer_client.get_load_balancer_health(lb_ocid)
                    if load_balancer_health.data.status != 'OK':
                        all_healthy = False
                        if tries % 10 == 0:
                            click.echo(f"## still waiting for all load balancers to go healthy, {lb_ocid} is {load_balancer_health.data.status}")
                        break
                else:
                    continue
                break
            else:
                continue
            break

        if all_healthy:
            click.echo("## all load balancers are healthy")
            sys.exit(0)

        time.sleep(2)
        tries += 1

    click.echo(f"## load balancers failed to go healthy in {ctx.obj['HEALTH_TIMEOUT']} minutes; giving up")
    sys.exit(1)

@click.group(invoke_without_command=False, context_settings=dict(max_content_width=120))
@click.option('--environment', required=True, envvar=['ENVIRONMENT', 'HCV_ENVIRONMENT'],
              help='jitsi environment')
@click.option('--role', envvar=['ROLE', 'SHARD_ROLE'], default=None, help='role to filter on')
@click.option('--pool', envvar=['INSTANCE_POOL_ID'], default=None, help='instance pool ID to use')
@click.option('--oracle_regions', envvar=['ORACLE_REGIONS'], default=None, help='list of oracle regions where instance pools reside, comma-separated')
@click.option('--inactive', envvar=['INACTIVE'], is_flag=True, default=False, help='load inactive pools (not ACTIVE or SCALING)')
@click.option('--debug', '-d', envvar=['DEBUG'], is_flag=True, default=False, help='debug mode')
@click.pass_context
def cli(ctx: click.Context, environment: str, role: str, pool: str, oracle_regions: str, inactive: bool, debug: bool):
    '''interact with jitsi oci instance pools'''
    if debug:
        click.echo("# starting pool.py")
        click.echo("## DEBUG: init context")
    init_click_context(ctx, environment, role, pool, oracle_regions, inactive, debug)
    if ctx.obj['DEBUG']:
        click.echo("## DEBUG: loading instance pools")
    load_instance_pools(ctx)

@cli.command('inventory', short_help='list all instance pools')
@click.pass_context
def inventory_cmd(ctx: click.Context):
    '''list all instance pools in json format'''
    list_instance_pools(ctx)

@cli.command('check_capacity', short_help='check that OCI has the host capacity to double the instance pools')
@click.option('--headroom', envvar=['CAPACITY_HEADROOM'], type=int, default=2, show_default=True,
              help='instances of spare capacity each pool needs on top of what doubling adds')
@click.pass_context
def check_capacity_cmd(ctx: click.Context, headroom: int):
    '''
    check that OCI has the host capacity to double the instance pools of a
    specified role; changes nothing, exits 1 if any pool is short or is not
    RUNNING at its full size, or if no pool is selected
    '''
    ctx.obj['CAPACITY_HEADROOM'] = headroom
    if not ctx.obj['FILTER']['ROLE'] and not ctx.obj['FILTER']['POOL']:
        click.echo("## must set ROLE or POOL for capacity checks")
        sys.exit(1)
    if not ready_to_double(ctx) or not check_capacity(ctx):
        sys.exit(1)

@cli.command('double', short_help='scale up existing instance pools to double')
@click.option('--wait', envvar=['WAIT'], is_flag=True, default=False, help='wait for pools to be in RUNNING state before exit')
@click.option('--wait-timeout', envvar=['POOL_WAIT_TIMEOUT'], type=float, default=20, show_default=True,
              help='minutes --wait gives the pools before it gives up and exits 1')
@click.option('--skip-capacity-check', envvar=['SKIP_CAPACITY_CHECK'], is_flag=True, default=False,
              help='double without first checking that OCI has the host capacity')
@click.option('--headroom', envvar=['CAPACITY_HEADROOM'], type=int, default=2, show_default=True,
              help='instances of spare capacity each pool needs on top of what doubling adds')
@click.pass_context
def double_cmd(ctx: click.Context, wait: bool, wait_timeout: float, skip_capacity_check: bool, headroom: int):
    '''
    double the size of existing instance pools of a specified role

    Checks first that every selected pool is RUNNING at its full size and
    that OCI does not report a shortage of host capacity for any pool, and
    resizes none of them if any check fails: pools doubled in some regions
    and skipped, or stuck waiting for capacity, in others is the state this
    is here to prevent. A capacity report that cannot be read does not stop
    the resize.
    '''
    ctx.obj['WAIT'] = wait
    ctx.obj['WAIT_TIMEOUT'] = wait_timeout
    ctx.obj['CAPACITY_HEADROOM'] = headroom
    if not ctx.obj['FILTER']['ROLE'] and not ctx.obj['FILTER']['POOL']:
        click.echo("## must set ROLE or POOL for scaling operations")
        sys.exit(1)
    if ctx.obj['INACTIVE']:
        click.echo("## double can only be carried out against active pools")
        sys.exit(1)
    if not ready_to_double(ctx):
        click.echo("## no pool was resized; read the pool inventory, and run this again when every pool is RUNNING at its full size")
        sys.exit(1)
    if skip_capacity_check:
        click.echo("## SKIP_CAPACITY_CHECK is set, doubling without checking host capacity")
    elif not check_capacity(ctx):
        click.echo("## ERROR: OCI does not have the host capacity to double every pool, so no pool was resized")
        click.echo("## wait for capacity, or set SKIP_CAPACITY_CHECK=true to double anyway")
        sys.exit(1)
    if not double_instance_pools(ctx):
        sys.exit(1)

@cli.command('halve', short_help='scale down existing instance pools to half')
@click.option('--minimum', envvar=['MINIMUM_POOL_SIZE'], default=1, help='minimum remaining pool size')
@click.option('--onlyip', envvar=['IP_ONLY'], is_flag=True, default=False, help='no-op that only lists IPs that would be scaled down')
@click.option('--wait', envvar=['WAIT'], is_flag=True, default=False, help='wait for pools to be in RUNNING state before exit')
@click.option('--wait-timeout', envvar=['POOL_WAIT_TIMEOUT'], type=float, default=20, show_default=True,
              help='minutes --wait gives the pools before it gives up and exits 1')
@click.pass_context
def halve_cmd(ctx: click.Context, minimum: int, onlyip: bool, wait: bool, wait_timeout: float):
    '''halve the size of existing instance pools of a specified role'''
    ctx.obj['MINIMUM_POOL_SIZE'] = minimum
    ctx.obj['WAIT'] = wait
    ctx.obj['WAIT_TIMEOUT'] = wait_timeout
    ctx.obj['IP_ONLY'] = onlyip
    ctx.obj['IP_HITLIST'] = []
    if not ctx.obj['FILTER']['ROLE'] and not ctx.obj['FILTER']['POOL']:
        click.echo("## must set ROLE or POOL for scaling operations")
        sys.exit(1)
    if ctx.obj['INACTIVE']:
        click.echo("## halve can only be carried out against active pools")
        sys.exit(1)
    if not halve_instance_pools(ctx):
        sys.exit(1)

@cli.command('lb_health', short_help='wait until all load balancers for pools are healthy')
@click.option('--timeout', default=10, help='minutes until the check times out')
@click.pass_context
def lb_health_cmd(ctx: click.Context, timeout: int):
    '''check and wait until all load balancers associated with the filters are healthy'''
    ctx.obj['HEALTH_TIMEOUT'] = timeout
    if not ctx.obj['FILTER']['ROLE']:
        click.echo("## must set ROLE for health check operations")
        sys.exit(1)

    wait_for_lb_health(ctx)

if __name__ == '__main__':
    cli()
