use super::{
    Framed, InputState, CLOSE_TIMEOUT, FRAME_INTERVAL, RESIZE_DEBOUNCE, START_TIMEOUT,
    WRITE_TIMEOUT,
};
use crate::{clipboard, Input, Phase, Shared, MAX_HEIGHT, MAX_WIDTH};
use ironrdp::{
    connector::{
        self,
        connection_activation::{ConnectionActivationSequence, ConnectionActivationState},
        Sequence,
    },
    core::{decode, WriteBuf},
    displaycontrol::{
        client::DisplayControlClient,
        pdu::{
            DeviceScaleFactor, DisplayControlMonitorLayout, DisplayControlPdu, MonitorLayoutEntry,
            MonitorOrientation,
        },
    },
    dvc::{encode_dvc_messages, DrdynvcClient},
    graphics::image_processing::PixelFormat,
    pdu::{
        input::fast_path::FastPathInputEvent,
        mcs::McsMessage,
        rdp::{
            autodetect::{AutoDetectRequest, AutoDetectResponse},
            headers::{ShareControlPdu, ShareDataPdu},
            multitransport::MultitransportResponsePdu,
        },
        x224::X224,
        Action,
    },
    session::{fast_path::ProcessorBuilder, image::DecodedImage, ActiveStage, ActiveStageOutput},
    svc::{ChannelFlags, SvcProcessorMessages},
};
use ironrdp_tokio::FramedWrite;
use std::time::Duration;
use tokio::{
    io::AsyncWriteExt as _,
    sync::watch,
    time::{self, MissedTickBehavior},
};

pub(super) async fn active(
    result: connector::ConnectionResult,
    mut wire: Framed,
    shared: &Shared,
    cancel: &mut watch::Receiver<bool>,
) -> Phase {
    let (mut width, mut height) = (result.desktop_size.width, result.desktop_size.height);
    if width == 0 || width > MAX_WIDTH || height == 0 || height > MAX_HEIGHT {
        return Phase::Protocol;
    }
    let channels = (result.io_channel_id, result.user_channel_id);
    let activation_template = result.connection_activation.reset_clone();
    let clipboard_id = result
        .static_channels
        .get_channel_id_by_type::<clipboard::Channel>();
    let drdynvc_id = result
        .static_channels
        .get_channel_id_by_type::<DrdynvcClient>();
    let mut clipboard_limit = Some(clipboard::ChunkLimit::default());
    let mut clipboard_clock = time::interval(Duration::from_secs(1));
    clipboard_clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut image = DecodedImage::new(PixelFormat::RgbA32, width, height);
    let mut stage = ActiveStage::new(result);
    let mut input = InputState::default();
    let mut pending_resize: Option<(u16, u16, u16)> = None;
    let mut last_resize_at: Option<time::Instant> = None;
    let mut last_applied_layout: Option<(u16, u16, u16)> = Some((width, height, 100));
    let mut clock = time::interval(FRAME_INTERVAL);
    clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut dirty = false;
    shared.activate(width, height);
    loop {
        if *cancel.borrow() {
            // Closing the TCP connection is sufficient even if the server is unresponsive.
            let _ = time::timeout(CLOSE_TIMEOUT, async {
                let released = input.events(Input::ReleaseAll, width, height);
                write_input(&mut stage, &mut image, &mut wire, channels, &released).await?;
                let outputs = stage.graceful_shutdown().map_err(|_| Phase::Protocol)?;
                write_outputs(&mut wire, channels, outputs, &mut dirty).await?;
                wire.get_inner_mut()
                    .0
                    .shutdown()
                    .await
                    .map_err(|_| Phase::Disconnected)
            })
            .await;
            return Phase::Disconnected;
        }
        // read_pdu is cancel safe; cancelling a partial write is only allowed when dropping the session.
        let mut direct_demand_active: Option<Vec<u8>> = None;
        let outputs = tokio::select! {
            _ = cancel.changed() => continue,
            packet = wire.read_pdu() => {
                let Ok((action, data)) = packet else { return Phase::Disconnected; };
                if action == Action::X224 {
                    match classify_active_x224(&data, channels.0, clipboard_id, drdynvc_id) {
                        ActiveX224Disposition::Disconnect => return Phase::Disconnected,
                        ActiveX224Disposition::Ignore => continue,
                        ActiveX224Disposition::DirectDemandActive => {
                            direct_demand_active = Some(data.to_vec());
                            Ok(Vec::new())
                        }
                        ActiveX224Disposition::Drdynvc => {
                            let Ok(mut out) = stage.process(&mut image, action, &data) else {
                                continue;
                            };
                            if let Some(resize_frame) = take_ready_resize_frame(
                                &mut stage,
                                &mut pending_resize,
                                &mut last_resize_at,
                                &mut last_applied_layout,
                            ) {
                                out.push(ActiveStageOutput::ResponseFrame(resize_frame));
                            }
                            Ok(out)
                        }
                        ActiveX224Disposition::Clipboard(user_data) => {
                            if !clipboard_limit
                                .as_mut()
                                .is_some_and(|state| state.accept(user_data))
                            {
                                // Ignore a malformed/oversized clipboard without taking down the desktop.
                                if clipboard_limit.take().is_some() {
                                    if let Some(channel) =
                                        stage.get_svc_processor_mut::<clipboard::Channel>()
                                    {
                                        channel.disable();
                                    }
                                }
                                continue;
                            }
                            let mut out = match stage.process(&mut image, action, &data) {
                                Ok(out) => out,
                                Err(_) => {
                                    if let Some(channel) =
                                        stage.get_svc_processor_mut::<clipboard::Channel>()
                                    {
                                        channel.disable();
                                    }
                                    continue;
                                }
                            };
                            if let Ok(clip_out) = clipboard_outputs(&mut stage) {
                                out.extend(clip_out);
                            }
                            Ok(out)
                        }
                        ActiveX224Disposition::ProcessIo => stage.process(&mut image, action, &data),
                    }
                } else {
                    stage.process(&mut image, action, &data)
                }
            }
            _ = shared.wake_clipboard.notified(), if clipboard_id.is_some() => clipboard_outputs(&mut stage),
            _ = clipboard_clock.tick(), if clipboard_id.is_some() => clipboard_outputs(&mut stage),
            _ = time::sleep_until(
                last_resize_at.map_or_else(time::Instant::now, |t| t + RESIZE_DEBOUNCE)
            ), if pending_resize.is_some() && display_control_ready(&mut stage) => {
                match take_ready_resize_frame(
                    &mut stage,
                    &mut pending_resize,
                    &mut last_resize_at,
                    &mut last_applied_layout,
                ) {
                    Some(frame) => Ok(vec![ActiveStageOutput::ResponseFrame(frame)]),
                    None => continue,
                }
            }
            event = next_input(shared) => {
                if let Input::Resize {
                    width: req_w,
                    height: req_h,
                    scale: req_scale,
                } = event
                {
                    pending_resize = Some((req_w, req_h, req_scale));
                    if let Some(frame) = take_ready_resize_frame(
                        &mut stage,
                        &mut pending_resize,
                        &mut last_resize_at,
                        &mut last_applied_layout,
                    ) {
                        Ok(vec![ActiveStageOutput::ResponseFrame(frame)])
                    } else {
                        continue;
                    }
                } else {
                    let events = input.events(event, width, height);
                    let write = write_input(&mut stage, &mut image, &mut wire, channels, &events);
                    let result = tokio::select! {
                        biased;
                        _ = cancel.changed() => return Phase::Disconnected,
                        result = time::timeout(WRITE_TIMEOUT, write) => result,
                    };
                    match result {
                        Ok(Ok(())) => continue,
                        Ok(Err(phase)) => return phase,
                        Err(_) => return Phase::Timeout,
                    }
                }
            }
            _ = clock.tick(), if dirty => {
                shared.publish(width, height, image.data());
                dirty = false;
                continue;
            }
        };
        let Ok(outputs) = outputs else {
            return Phase::Protocol;
        };
        let mut activation = if let Some(raw_demand) = direct_demand_active {
            (Box::new(activation_template.reset_clone()), Some(raw_demand))
        } else {
            let result = tokio::select! {
                biased;
                _ = cancel.changed() => return Phase::Disconnected,
                result = time::timeout(WRITE_TIMEOUT, write_outputs(&mut wire, channels, outputs, &mut dirty)) => result,
            };
            match result {
                Ok(Ok(None)) => continue,
                Ok(Ok(Some(act))) => (act, None),
                Ok(Err(phase)) => return phase,
                Err(_) => return Phase::Timeout,
            }
        };
        // Complete the MS-RDPBCGR §1.3.1.3 Deactivation-Reactivation Sequence (used by bastion hosts
        // when splicing a downstream Windows target 1–2s after initial splash, and by Windows RDS
        // when applying session resolution / policy). Safely handle interleaved SVC/data PDUs and
        // resize the framebuffer whenever the reactivated desktop dimensions change.
        let reactivated = tokio::select! {
            biased;
            _ = cancel.changed() => return Phase::Disconnected,
            result = time::timeout(
                START_TIMEOUT,
                reactivate(
                    &mut wire,
                    &mut activation.0,
                    activation.1.as_deref(),
                    channels,
                    clipboard_id,
                    drdynvc_id,
                    &mut clipboard_limit,
                    &mut stage,
                    &mut image,
                ),
            ) => result,
        };
        let final_state = match reactivated {
            Ok(Ok(state)) => state,
            Ok(Err(phase)) => return phase,
            Err(_) => return Phase::Timeout,
        };
        let ConnectionActivationState::Finalized {
            io_channel_id,
            user_channel_id,
            desktop_size,
            share_id,
            enable_server_pointer,
            pointer_software_rendering,
        } = final_state
        else {
            return Phase::Protocol;
        };
        if (io_channel_id, user_channel_id) != channels
            || desktop_size.width == 0
            || desktop_size.width > MAX_WIDTH
            || desktop_size.height == 0
            || desktop_size.height > MAX_HEIGHT
        {
            return Phase::Protocol;
        }
        input = InputState::default();
        if (desktop_size.width, desktop_size.height) != (width, height) {
            width = desktop_size.width;
            height = desktop_size.height;
            image = DecodedImage::new(PixelFormat::RgbA32, width, height);
            shared.activate(width, height);
            dirty = true;
        }
        let current_scale = last_applied_layout.map_or(100, |(_, _, s)| s);
        last_applied_layout = Some((width, height, current_scale));
        stage.set_share_id(share_id);
        stage.set_enable_server_pointer(enable_server_pointer);
        stage.set_fastpath_processor(
            ProcessorBuilder {
                io_channel_id,
                user_channel_id,
                share_id,
                enable_server_pointer,
                pointer_software_rendering,
                bulk_decompressor: None,
            }
            .build(),
        );
    }
}

enum ActiveX224Disposition<'a> {
    Disconnect,
    Ignore,
    DirectDemandActive,
    Clipboard(&'a [u8]),
    Drdynvc,
    ProcessIo,
}

fn is_benign_unhandled_share_data(pdu: &ShareDataPdu) -> bool {
    matches!(
        pdu,
        ShareDataPdu::Synchronize(_)
            | ShareDataPdu::Control(_)
            | ShareDataPdu::FontList(_)
            | ShareDataPdu::FontMap(_)
            | ShareDataPdu::MonitorLayout(_)
            | ShareDataPdu::FrameAcknowledge(_)
            | ShareDataPdu::PlaySound(_)
            | ShareDataPdu::BitmapCachePersistentList(_)
            | ShareDataPdu::BitmapCacheErrorPdu(_)
            | ShareDataPdu::SetKeyboardImeStatus(_)
            | ShareDataPdu::OffscreenCacheErrorPdu(_)
            | ShareDataPdu::DrawNineGridErrorPdu(_)
            | ShareDataPdu::DrawGdiPusErrorPdu(_)
            | ShareDataPdu::ArcStatusPdu(_)
            | ShareDataPdu::StatusInfoPdu(_)
    )
}

fn classify_active_x224<'a>(
    frame: &'a [u8],
    io_channel_id: u16,
    clipboard_id: Option<u16>,
    drdynvc_id: Option<u16>,
) -> ActiveX224Disposition<'a> {
    let Ok(mcs) = decode::<X224<McsMessage<'a>>>(frame) else {
        return ActiveX224Disposition::ProcessIo;
    };
    match mcs.0 {
        McsMessage::DisconnectProviderUltimatum(_) => ActiveX224Disposition::Disconnect,
        McsMessage::SendDataIndication(ind) => {
            if Some(ind.channel_id) == clipboard_id {
                let user_data = match ind.user_data {
                    std::borrow::Cow::Borrowed(slice) => slice,
                    std::borrow::Cow::Owned(_) => &[],
                };
                return ActiveX224Disposition::Clipboard(user_data);
            }
            if Some(ind.channel_id) == drdynvc_id {
                return ActiveX224Disposition::Drdynvc;
            }
            if ind.channel_id != io_channel_id {
                // Ignore packets on unjoined / auxiliary MCS channels injected by bastion proxies.
                return ActiveX224Disposition::Ignore;
            }
            let Ok(ctx) = connector::legacy::decode_send_data_indication(frame) else {
                return ActiveX224Disposition::ProcessIo;
            };
            match connector::legacy::decode_io_channel(ctx) {
                Ok(connector::legacy::IoChannelPdu::Data(data_ctx)) => {
                    if is_benign_unhandled_share_data(&data_ctx.pdu) {
                        ActiveX224Disposition::Ignore
                    } else {
                        ActiveX224Disposition::ProcessIo
                    }
                }
                Ok(_) => ActiveX224Disposition::ProcessIo,
                Err(_) => {
                    if let Ok(sc) = connector::legacy::decode_share_control(ctx) {
                        if matches!(sc.pdu, ShareControlPdu::ServerDemandActive(_)) {
                            return ActiveX224Disposition::DirectDemandActive;
                        }
                    }
                    ActiveX224Disposition::Ignore
                }
            }
        }
        _ => ActiveX224Disposition::Ignore,
    }
}

fn clipboard_outputs(
    stage: &mut ActiveStage,
) -> ironrdp::session::SessionResult<Vec<ActiveStageOutput>> {
    let Some(channel) = stage.get_svc_processor_mut::<clipboard::Channel>() else {
        return Ok(Vec::new());
    };
    let messages = channel.tick();
    if messages.is_empty() {
        return Ok(Vec::new());
    }
    stage
        .process_svc_processor_messages::<clipboard::Channel>(messages.into())
        .map(|bytes| vec![ActiveStageOutput::ResponseFrame(bytes)])
}

async fn decline_multitransport(
    wire: &mut Framed,
    channels: (u16, u16),
    request_id: u32,
) -> Result<(), Phase> {
    let abort = MultitransportResponsePdu::abort(request_id);
    let mut buf = WriteBuf::new();
    if connector::encode_send_data_request(channels.1, channels.0, &abort, &mut buf).is_ok()
        && !buf.filled().is_empty()
    {
        wire.write_all(buf.filled())
            .await
            .map_err(|_| Phase::Disconnected)?;
    }
    Ok(())
}

fn display_control_ready(stage: &mut ActiveStage) -> bool {
    stage.get_dvc::<DisplayControlClient>().is_some_and(|dvc| {
        dvc.is_open()
            && dvc
                .channel_processor_downcast_ref::<DisplayControlClient>()
                .is_some_and(DisplayControlClient::ready)
    })
}

fn take_ready_resize_frame(
    stage: &mut ActiveStage,
    pending_resize: &mut Option<(u16, u16, u16)>,
    last_resize_at: &mut Option<time::Instant>,
    last_applied_layout: &mut Option<(u16, u16, u16)>,
) -> Option<Vec<u8>> {
    let (req_w, req_h, req_scale) = (*pending_resize)?;
    if !display_control_ready(stage) {
        return None;
    }
    if last_resize_at.is_some_and(|t| t.elapsed() < RESIZE_DEBOUNCE) {
        return None;
    }
    *pending_resize = None;
    if *last_applied_layout == Some((req_w, req_h, req_scale)) {
        return None;
    }

    let channel_id = stage.get_dvc::<DisplayControlClient>()?.channel_id()?;
    let (adj_w, adj_h) =
        MonitorLayoutEntry::adjust_display_size(u32::from(req_w), u32::from(req_h));
    let adj_h = adj_h & !1;
    let phys_w = (adj_w * 2540 / (96 * u32::from(req_scale))).clamp(10, 10_000);
    let phys_h = (adj_h * 2540 / (96 * u32::from(req_scale))).clamp(10, 10_000);
    let orientation = if adj_w >= adj_h {
        MonitorOrientation::Landscape
    } else {
        MonitorOrientation::Portrait
    };
    let device_scale = if req_scale >= 180 {
        DeviceScaleFactor::Scale180Percent
    } else if req_scale >= 140 {
        DeviceScaleFactor::Scale140Percent
    } else {
        DeviceScaleFactor::Scale100Percent
    };
    let entry = MonitorLayoutEntry::new_primary(adj_w, adj_h)
        .ok()?
        .with_orientation(orientation)
        .with_desktop_scale_factor(u32::from(req_scale))
        .ok()?
        .with_device_scale_factor(device_scale)
        .with_physical_dimensions(phys_w, phys_h)
        .ok()?;
    let pdu: DisplayControlPdu = DisplayControlMonitorLayout::new(&[entry]).ok()?.into();
    let svc_messages =
        encode_dvc_messages(channel_id, vec![Box::new(pdu)], ChannelFlags::empty()).ok()?;
    let frame = stage
        .process_svc_processor_messages(SvcProcessorMessages::<DrdynvcClient>::new(svc_messages))
        .ok()?;

    *last_resize_at = Some(time::Instant::now());
    *last_applied_layout = Some((req_w, req_h, req_scale));
    Some(frame)
}

#[allow(clippy::too_many_arguments)]
async fn reactivate(
    wire: &mut Framed,
    activation: &mut ConnectionActivationSequence,
    initial_demand_active: Option<&[u8]>,
    channels: (u16, u16),
    clipboard_id: Option<u16>,
    drdynvc_id: Option<u16>,
    clipboard_limit: &mut Option<clipboard::ChunkLimit>,
    stage: &mut ActiveStage,
    image: &mut DecodedImage,
) -> Result<ConnectionActivationState, Phase> {
    let mut buf = WriteBuf::new();
    let mut pending_first = initial_demand_active;

    loop {
        if let state @ ConnectionActivationState::Finalized { .. } =
            activation.connection_activation_state()
        {
            return Ok(state);
        }

        if activation.next_pdu_hint().is_none() {
            buf.clear();
            let written = activation
                .step_no_input(&mut buf)
                .map_err(|_| Phase::Protocol)?;
            if written.size().is_some() && !buf.filled().is_empty() {
                wire.write_all(buf.filled())
                    .await
                    .map_err(|_| Phase::Disconnected)?;
            }
            continue;
        }

        let frame_vec = if let Some(first) = pending_first.take() {
            first.to_vec()
        } else {
            let (action, bytes) = wire.read_pdu().await.map_err(|_| Phase::Disconnected)?;
            if action != Action::X224 {
                // Ignore pre-deactivation FastPath updates still draining from the socket.
                continue;
            }
            bytes.to_vec()
        };

        let Ok(mcs) = decode::<X224<McsMessage<'_>>>(&frame_vec) else {
            continue;
        };
        let ind = match mcs.0 {
            McsMessage::DisconnectProviderUltimatum(_) => return Err(Phase::Disconnected),
            McsMessage::SendDataIndication(ind) => ind,
            _ => continue,
        };

        if Some(ind.channel_id) == clipboard_id {
            if clipboard_limit
                .as_mut()
                .is_some_and(|state| state.accept(ind.user_data.as_ref()))
            {
                let _ = stage.process(image, Action::X224, &frame_vec);
                if let Ok(clip_out) = clipboard_outputs(stage) {
                    let mut dummy_dirty = false;
                    let _ = write_outputs(wire, channels, clip_out, &mut dummy_dirty).await;
                }
            }
            continue;
        }
        if Some(ind.channel_id) == drdynvc_id {
            if let Ok(dvc_out) = stage.process(image, Action::X224, &frame_vec) {
                let mut dummy_dirty = false;
                let _ = write_outputs(wire, channels, dvc_out, &mut dummy_dirty).await;
            }
            continue;
        }
        if ind.channel_id != channels.0 {
            continue;
        }

        let Ok(send_ctx) = connector::legacy::decode_send_data_indication(&frame_vec) else {
            continue;
        };
        if let Ok(connector::legacy::IoChannelPdu::MultitransportRequest(req)) =
            connector::legacy::decode_io_channel(send_ctx)
        {
            decline_multitransport(wire, channels, req.request_id).await?;
            continue;
        }

        let Ok(sc) = connector::legacy::decode_share_control(send_ctx) else {
            continue;
        };

        match activation.connection_activation_state() {
            ConnectionActivationState::CapabilitiesExchange { .. } => match sc.pdu {
                ShareControlPdu::ServerDeactivateAll(_) | ShareControlPdu::Data(_) => continue,
                ShareControlPdu::ServerDemandActive(_) => {
                    buf.clear();
                    let written = activation
                        .step(&frame_vec, &mut buf)
                        .map_err(|_| Phase::Protocol)?;
                    if written.size().is_some() && !buf.filled().is_empty() {
                        wire.write_all(buf.filled())
                            .await
                            .map_err(|_| Phase::Disconnected)?;
                    }
                }
                ShareControlPdu::ClientConfirmActive(_) => continue,
            },
            ConnectionActivationState::ConnectionFinalization { share_id, .. } => match sc.pdu {
                ShareControlPdu::ServerDeactivateAll(_) => {
                    *activation = activation.reset_clone();
                    continue;
                }
                ShareControlPdu::ServerDemandActive(_) => {
                    *activation = activation.reset_clone();
                    buf.clear();
                    let written = activation
                        .step(&frame_vec, &mut buf)
                        .map_err(|_| Phase::Protocol)?;
                    if written.size().is_some() && !buf.filled().is_empty() {
                        wire.write_all(buf.filled())
                            .await
                            .map_err(|_| Phase::Disconnected)?;
                    }
                }
                ShareControlPdu::Data(data_hdr) => match data_hdr.share_data_pdu {
                    ShareDataPdu::Synchronize(_)
                    | ShareDataPdu::Control(_)
                    | ShareDataPdu::ServerSetErrorInfo(_)
                    | ShareDataPdu::FontMap(_) => {
                        buf.clear();
                        let written = activation
                            .step(&frame_vec, &mut buf)
                            .map_err(|_| Phase::Protocol)?;
                        if written.size().is_some() && !buf.filled().is_empty() {
                            wire.write_all(buf.filled())
                                .await
                                .map_err(|_| Phase::Disconnected)?;
                        }
                    }
                    ShareDataPdu::AutoDetectReq(AutoDetectRequest::RttRequest {
                        sequence_number,
                        ..
                    }) => {
                        let rsp = AutoDetectResponse::RttResponse { sequence_number };
                        buf.clear();
                        if connector::legacy::encode_share_data(
                            channels.1,
                            channels.0,
                            share_id,
                            ShareDataPdu::AutoDetectRsp(rsp),
                            &mut buf,
                        )
                        .is_ok()
                            && !buf.filled().is_empty()
                        {
                            wire.write_all(buf.filled())
                                .await
                                .map_err(|_| Phase::Disconnected)?;
                        }
                    }
                    _ => continue,
                },
                ShareControlPdu::ClientConfirmActive(_) => continue,
            },
            ConnectionActivationState::Finalized { .. } | ConnectionActivationState::Consumed => {
                break
            }
        }
    }

    match activation.connection_activation_state() {
        state @ ConnectionActivationState::Finalized { .. } => Ok(state),
        _ => Err(Phase::Protocol),
    }
}

async fn next_input(shared: &Shared) -> Input {
    loop {
        if let Some(input) = shared.input() {
            return input;
        }
        shared.wake_input.notified().await;
    }
}

async fn write_outputs(
    wire: &mut Framed,
    channels: (u16, u16),
    outputs: Vec<ActiveStageOutput>,
    dirty: &mut bool,
) -> Result<Option<Box<ConnectionActivationSequence>>, Phase> {
    let mut pending_activation = None;
    for output in outputs {
        match output {
            ActiveStageOutput::ResponseFrame(bytes) if !bytes.is_empty() => wire
                .write_all(&bytes)
                .await
                .map_err(|_| Phase::Disconnected)?,
            ActiveStageOutput::GraphicsUpdate(_) => *dirty = true,
            ActiveStageOutput::Terminate(_) => return Err(Phase::Disconnected),
            ActiveStageOutput::DeactivateAll(activation) => {
                pending_activation = Some(activation);
            }
            ActiveStageOutput::MultitransportRequest(req) => {
                decline_multitransport(wire, channels, req.request_id).await?;
            }
            _ => {}
        }
    }
    Ok(pending_activation)
}

async fn write_input(
    stage: &mut ActiveStage,
    image: &mut DecodedImage,
    wire: &mut Framed,
    channels: (u16, u16),
    events: &[FastPathInputEvent],
) -> Result<(), Phase> {
    for events in events.chunks(120) {
        let outputs = stage
            .process_fastpath_input(image, events)
            .map_err(|_| Phase::Protocol)?;
        write_outputs(wire, channels, outputs, &mut false).await?;
    }
    Ok(())
}
