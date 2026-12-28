#!/bin/bash

[ -z "$LOCAL_DEV_DIR" ] && LOCAL_DEV_DIR="$(realpath "$HOME")"
[ -z "$MERGED_DIR" ] && MERGED_DIR="$HOME/merged"
[ -z "$CUSTOMIZATION_DIRNAME" ] && CUSTOMIZATION_DIRNAME="infra-customizations-private"

[ ! -d "$MERGED_DIR" ] && mkdir -p $MERGED_DIR

rsync --exclude '.git/' --exclude '.terraform' --exclude '.claude/worktrees/' -av $LOCAL_DEV_DIR/infra-provisioning $MERGED_DIR
rsync --exclude '.git/' --exclude '.terraform' --exclude '.claude/worktrees/' -av $LOCAL_DEV_DIR/infra-configuration $MERGED_DIR

rsync --exclude '.git/' --exclude '.terraform' --exclude '.claude/worktrees/' -av $LOCAL_DEV_DIR/$CUSTOMIZATION_DIRNAME/ $MERGED_DIR/infra-provisioning
rsync --exclude '.git/' --exclude '.terraform' --exclude '.claude/worktrees/' -av $LOCAL_DEV_DIR/$CUSTOMIZATION_DIRNAME/ $MERGED_DIR/infra-configuration

cd $MERGED_DIR

if [ -n "$1" ]; then
    exec $1
fi
