#!/usr/bin/env python3
# pip install oci

import argparse
import sys
import oci
import json
import datetime

from hcvlib import delete_image, get_oracle_image_list_by_search, update_image_tags, get_oracle_image_by_id, update_image_shapes, get_image_shapes

OPERATING_SYSTEM = 'Canonical Ubuntu'
OPERATING_SYSTEM_VERSIONS = ['18.04', '20.04', '22.04', '24.04']
IMAGE_LIFECYCLE_STATE = "AVAILABLE"

def warning(warn_str):
    sys.stderr.write(warn_str)

def date_time_converter(o):
    if isinstance(o, datetime.datetime):
        return o.__str__()

def image_data_from_image_obj(image, tag_namespace):
    # look for jitsi tags if environment tags aren't found
    if not tag_namespace in image.defined_tags:
        if 'jitsi' in image.defined_tags:
            image_tags = image.defined_tags['jitsi']
        else:
            image_tags = []
    else:
        image_tags = image.defined_tags[tag_namespace] or []

    return {'image_ts': image.time_created,
            'image_epoch_ts':image_tags.get('TS'),
            'image_type':image_tags.get('Type'),
            'image_architecture': image_tags.get('Arch'),
            'image_base_type': image_tags.get('BaseImageType'),
            'image_base_ocid': image_tags.get('BaseImageOCID'),
            'image_version':image_tags.get('Version'),
            'image_build':image_tags.get('build_id'),
            'image_environment_type':image_tags.get('environment_type'),
            'image_meta_version':image_tags.get('MetaVersion'),
            'image_version':image_tags.get('Version'),
            'image_name': image.display_name,
            'image_id': image.id,
            'image_status': image.lifecycle_state,
            'image_compartment_id':image.compartment_id
            }


def tag_for_image_ns(tags,tag_name, tag_value,tag_namespace):
    if tag_namespace in tags and tag_name in tags[tag_namespace]:
        if tags[tag_namespace][tag_name] == tag_value:
            return True

    return False

def tag_for_image(image, tag_name, tag_value, tag_namespace):
    if tag_for_image_ns(image.defined_tags, tag_name, tag_value, tag_namespace):
        return True
    else:
        if tag_for_image_ns(image.defined_tags, tag_name, tag_value,'jitsi'):
            return True        
        else:
            return False

def list_images_paginated(compute, compartment_id):
    images = []
    for os in OPERATING_SYSTEM_VERSIONS:
        # Listing images is a paginated call, so we can use the oci.pagination module to get all results without having to manually handle page tokens
        list_images_response = oci.pagination.list_call_get_all_results(
            compute.list_images,
            compartment_id,
            operating_system=OPERATING_SYSTEM,
            operating_system_version=os,
            lifecycle_state=IMAGE_LIFECYCLE_STATE
        )
        images = images + list_images_response.data
    return images

def images_in_use(config, region):
    identity = oci.identity.IdentityClient(config)
    compute = oci.core.ComputeClient(config)
    compute.base_client.set_region(region)
    management = oci.core.ComputeManagementClient(config)
    management.base_client.set_region(region)

    compartments = [config['tenancy']] + [c.id for c in oci.pagination.list_call_get_all_results(
        identity.list_compartments, config['tenancy'], compartment_id_in_subtree=True, lifecycle_state='ACTIVE').data]

    in_use = set()
    for compartment_id in compartments:
        for instance in oci.pagination.list_call_get_all_results(compute.list_instances, compartment_id).data:
            if instance.lifecycle_state != 'TERMINATED':
                in_use.add(instance.image_id)
        # an instance configuration that names a deleted image makes every later pool scale-up fail
        for summary in oci.pagination.list_call_get_all_results(management.list_instance_configurations, compartment_id).data:
            details = management.get_instance_configuration(summary.id).data.instance_details
            source = getattr(getattr(details, 'launch_details', None), 'source_details', None)
            if getattr(source, 'image_id', None):
                in_use.add(source.image_id)
    return in_use

def get_image_list(compute, compartment_id, tenancy_id, tag_namespace, type, version):
    tenancy_images = list_images_paginated(compute, tenancy_id)
    compartment_images = list_images_paginated(compute, compartment_id)
    images = tenancy_images + compartment_images

    return filter_images(images, tag_namespace=tag_namespace, type=type, version=version)

    # filter images based on type and version
def filter_images(images, tag_namespace, type, version):
    filtered_images = []
    for image in images:
        if tag_for_image(image, tag_name="Type", tag_value=type, tag_namespace=tag_namespace):
            if version == "latest":
                filtered_images.append(image)
            else:
                if tag_for_image(image, tag_name="Version", tag_value=version, tag_namespace=tag_namespace):
                    filtered_images.append(image)

    # sort images desc by creation date
    filtered_images_by_ts = []
    for filtered_image in filtered_images:
        filtered_images_by_ts.append(image_data_from_image_obj(filtered_image, tag_namespace))

    filtered_images_by_ts=sorted(filtered_images_by_ts,key=lambda timg: timg['image_ts'], reverse=True)

    # return filtered and sorted images
    return filtered_images_by_ts


parser = argparse.ArgumentParser(description='Produce a list of oracle custom images for use in jitsi infrastructure')
parser.add_argument('--type', action='store',
                    help='Type of images (JVB or Base)', default='JVB')
parser.add_argument('--version', action='store',
                    help='Version of package (defaults to most recent)', default='latest')
parser.add_argument('--region', action='store', help='Oracle Region', default='eu-frankfurt-1')
parser.add_argument('--architecture', action='store', help='Architecture', default='x86_64')
parser.add_argument('--compartment_id', action='store', help='Oracle Compartment Id', default='ocid1.compartment.oc1..aaaaaaaaqhjkvm74j5cz4cfbs5r3mumnvbujxbmn2vmjqzpeuzizfdtm4i4a')
parser.add_argument('--tenancy_id', action='store', help='Oracle tenancy', default='ocid1.tenancy.oc1..aaaaaaaakxqd22zn5pin6sjgluadmjovlxqrd7sakqm2suiy3xkgg2bac3hq')
parser.add_argument('--tag_namespace', action='store', help='Oracle Compartment Id', default='jitsi')
parser.add_argument('--image_details', action='store', help='Oracle Image Details', default=False)
parser.add_argument('--clean', action='store',
                   help='Count of images (JVB or Base) to leave', default=None)
parser.add_argument('--delete', action='store_true',
                   help='Delete images (JVB or Base) during clean operation', default=False)
parser.add_argument('--tag_production', action='store_true',
                   help='Tag image as having been used in production', default=False)
parser.add_argument('--get_shape_compatibility', action='store_true',
                   help='Show shapes for image compatibility', default=False)
parser.add_argument('--add_shape_compatibility', action='store_true',
                   help='Add shapes for image compatibility', default=False)
parser.add_argument('--image_id', action='store',
                   help='Image ID to tag or update', default='')
parser.add_argument('--update_version_tags', action='store_true',
                   help='Update version tags on an existing image with actual installed versions', default=False)
parser.add_argument('--jicofo_version', action='store',
                   help='Jicofo version for tag update', default='')
parser.add_argument('--jitsi_meet_version', action='store',
                   help='Jitsi Meet version for tag update', default='')
parser.add_argument('--prosody_version', action='store',
                   help='Prosody version for tag update', default='')
parser.add_argument('--get_image_details_by_id', action='store_true',
                   help='Get image details by image_id (use with --image_id)', default=False)

args = parser.parse_args()

if args.version != "latest" and not args.version.endswith("-1") and not args.type=='Signal':
    args.version = args.version + "-1"

config = oci.config.from_file()
compute_client = oci.core.ComputeClient(config)
compute_client.base_client.set_region(args.region)


version = args.version


if args.clean:
    # if we are cleaning do not filter by version
    version = False

    # old way, now deprecated in favor of search API
#    found_images = get_image_list(compute_client, args.compartment_id, args.tenancy_id, args.tag_namespace, args.type, version)
    # only clean images that are not tagged with freeform-tag  'production-image'
    found_images = get_oracle_image_list_by_search(args.type, version, [args.region], config, args.architecture)

    non_prod_images = [ x for x in found_images if not x['image_production'] ]
    prod_images = [ x for x in found_images if x['image_production'] ]

    #if we have more images than we've been told to keep
    clean_count = int(args.clean)
    in_use = set()
    if len(non_prod_images) > clean_count or len(prod_images) > clean_count:
        in_use = images_in_use(config, args.region)
    if len(non_prod_images) > clean_count:
        #now take the bottom args.clean->N items and delete them
        for i in non_prod_images[clean_count:]:
            if i['image_id'] in in_use:
                print(('Keep in-use %s image %s (%s)'%(args.type,i['image_version'],i['image_id'])))
                continue
            if args.delete:
                print(("Delete non_prod_images %s image, image_id %s"%(args.type,i['image_name'])))
                delete_image(compute_client, i['image_id'])
            else:
               print(('Clean non_prod_images candidate %s %s (%s) %s'%(args.type,i['image_version'],i['image_id'],i['image_ts'])))
    else:
       print(("No non_prod_images cleanup needed for %s, only %s images found"%(args.type,len(non_prod_images))))

    if len(prod_images) > clean_count:
        #now take the bottom args.clean->N items and delete them
        for i in prod_images[clean_count:]:
            if i['image_id'] in in_use:
                print(('Keep in-use %s image %s (%s)'%(args.type,i['image_version'],i['image_id'])))
                continue
            if args.delete:
                print(("Delete prod_images %s image, image_id %s"%(args.type,i['image_name'])))
                delete_image(compute_client, i['image_id'])
            else:
               print(('Clean prod_images candidate %s %s (%s) %s'%(args.type,i['image_version'],i['image_id'],i['image_ts'])))
    else:
       print(("No prod_images cleanup needed for %s, only %s images found"%(args.type,len(prod_images))))

elif args.get_shape_compatibility:
    shapes=['VM.Standard.E3.Flex', 'VM.Standard.E4.Flex', 'VM.Standard.E5.Flex', 'VM.Standard.E6.Flex', 'VM.GPU.A10.1','VM.GPU.A10.2', 'VM.GPU2.1']
    if not args.image_id:
        print("No image_id provided, exiting...", file=sys.stderr)
        exit(2)
    else:
        found_image = get_oracle_image_by_id(args.image_id, args.region)
        print(found_image)
        # entries = get_image_shapes(found_image)
        # for e in entries:
        #     print(e)

elif args.add_shape_compatibility:
    shapes_by_arch={
        'x86_64': ['VM.Standard.E3.Flex', 'VM.Standard.E4.Flex', 'VM.Standard.E5.Flex', 'VM.Standard.E6.Flex', 'VM.GPU.A10.1','VM.GPU.A10.2', 'VM.GPU2.1'],
        'aarch64': ['VM.Standard.A1.Flex','VM.Standard.A2.Flex']
    }
    if not args.image_id:
        print("No image_id provided, exiting...", file=sys.stderr)
        exit(2)
    else:
        found_image = get_oracle_image_by_id(args.image_id, args.region)
        if found_image:
            if found_image.defined_tags['jitsi'] and 'Arch' in found_image.defined_tags['jitsi']:
                arch = found_image.defined_tags['jitsi']['Arch']
            else:
                arch = 'x86_64'

            if arch in shapes_by_arch:
                if update_image_shapes(found_image, shapes_by_arch[arch]):
                    print('Updated compatible shapes for image {}'.format(found_image.display_name))
                else:
                    print('No shape compatibility updates needed for image {}'.format(found_image.display_name))

elif args.tag_production:
    if not args.image_id:
        print("No image_id provided, exiting...", file=sys.stderr)
        exit(2)
    else:
        found_image = get_oracle_image_by_id(args.image_id, args.region)

        update_image_tags(found_image, {'production-image': 'true'})

elif args.update_version_tags:
    if not args.image_id:
        print("No image_id provided, exiting...", file=sys.stderr)
        exit(2)

    found_image = get_oracle_image_by_id(args.image_id, args.region)
    if not found_image:
        print(f"Image not found: {args.image_id}")
        exit(3)

    # Build new version string
    signal_version = f"{args.jicofo_version}-{args.jitsi_meet_version}-{args.prosody_version}"

    # Get the tag namespace to use
    tag_ns = args.tag_namespace

    # Name format: BuildSignal-{region}-{env}-{Version tag}-{timestamp}
    # Region, env and a hotfix jicofo version (1183-hf) all contain '-', so swap the
    # old Version tag as a whole instead of indexing the name's '-' parts
    old_name = found_image.display_name
    old_version = found_image.defined_tags.get(tag_ns, {}).get('Version', '')
    name_head, _, name_ts = old_name.rpartition('-')
    if old_version and name_head.endswith('-' + old_version):
        new_name = f"{name_head[:-len(old_version)]}{signal_version}-{name_ts}"
    else:
        warning(f"Name {old_name} does not end with Version tag '{old_version}', keeping the name\n")
        new_name = old_name

    # Update defined tags with actual versions
    new_defined_tags = {
        tag_ns: {
            'Version': signal_version,
            'Name': new_name
        }
    }

    print(f"Updating image {args.image_id}")
    print(f"  Old version tag: {found_image.defined_tags.get(tag_ns, {}).get('Version', 'N/A')}")
    print(f"  New version tag: {signal_version}")
    print(f"  Old name: {old_name}")
    print(f"  New name: {new_name}")

    # Update using OCI API
    compute = oci.core.ComputeClient(config)
    compute.base_client.set_region(args.region)

    update_details = {
        'display_name': new_name,
        'defined_tags': found_image.defined_tags,
        'freeform_tags': found_image.freeform_tags,
        'operating_system': found_image.operating_system,
        'operating_system_version': found_image.operating_system_version
    }

    # Merge new tags into existing defined_tags
    for ns in new_defined_tags:
        if ns not in update_details['defined_tags']:
            update_details['defined_tags'][ns] = {}
        update_details['defined_tags'][ns].update(new_defined_tags[ns])

    details = oci.core.models.UpdateImageDetails(**update_details)
    resp = compute.update_image(found_image.id, details)
    print(f"Image updated: {resp.data.display_name}")

elif args.get_image_details_by_id:
    if not args.image_id:
        print("No image_id provided, exiting...", file=sys.stderr)
        exit(2)

    found_image = get_oracle_image_by_id(args.image_id, args.region)
    if not found_image:
        warning(f"Image not found: {args.image_id}")
        exit(1)

    # Convert to same format as search results
    image_data = image_data_from_image_obj(found_image, args.tag_namespace)
    print(json.dumps(image_data, default=date_time_converter))

else:
    # Signal image versions are "<jicofo>-<jitsiMeet>-<prosody>". Any component may be a
    # wildcard, either spelled 'latest' (check-build-oracle-image-for-clouds.sh) or left
    # empty (build-signal-oracle.sh clears PROSODY_VERSION when it is asked for 'latest'),
    # meaning "whatever the newest image happens to carry for that component".
    search_version = version

    # split from the right, since the jicofo component may itself contain '-'
    # (matches rsplit() in jenkins/groovy/release-core/Jenkinsfile)
    def split_signal_version(signal_version):
        parts = signal_version.rsplit('-', 2)
        if len(parts) < 3:
            return None
        return parts

    # no server-side Version filter can express a wildcard component, so pull every
    # image of this type and architecture and match component by component
    def find_signal_image(jicofo, jitsi_meet, prosody):
        wanted = [jicofo, jitsi_meet, prosody]
        all_images = get_oracle_image_list_by_search(args.type, False, [args.region], config, args.architecture)
        # the search API returns newest first, but sort explicitly so "latest" is well defined
        all_images = sorted(all_images, key=lambda img: img['image_ts'], reverse=True)

        for img in all_images:
            img_parts = split_signal_version(img.get('image_version') or '')
            if not img_parts:
                continue
            if all(want == 'latest' or want == have for want, have in zip(wanted, img_parts)):
                if args.image_details:
                    print(json.dumps(img, default=date_time_converter))
                else:
                    print(img['image_id'])
                exit(0)

        warning('No image found matching type {} with jicofo={}, jitsi_meet={}, prosody={} and arch {}'.format(
            args.type, jicofo, jitsi_meet, prosody, args.architecture))
        exit(1)

    if args.type == 'Signal':
        components = None
        if args.jicofo_version or args.jitsi_meet_version or args.prosody_version:
            components = [args.jicofo_version, args.jitsi_meet_version, args.prosody_version]
        elif version and version != 'latest':
            components = split_signal_version(version)

        if components:
            # an empty component is a wildcard, same as an explicit 'latest'
            components = [c or 'latest' for c in components]
            if all(c == 'latest' for c in components):
                # every component is a wildcard, so the newest image of this type wins
                search_version = 'latest'
            elif any(c == 'latest' for c in components):
                find_signal_image(*components)
            else:
                search_version = '-'.join(components)

    # new way, using search API instead of brute force dump of all images
    found_images = get_oracle_image_list_by_search(args.type, search_version, [args.region], config, args.architecture)

    if len(found_images) > 0:
        if args.image_details:
            print(json.dumps(found_images[0], default = date_time_converter))
        else:
            print(found_images[0]['image_id'])
    else:
        warning('No image found matching type {} and version {} and arch {}'.format(args.type, search_version, args.architecture))
        exit(1)
