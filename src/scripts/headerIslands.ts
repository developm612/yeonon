/**
 * 캐시하는 공개 화면의 헤더에 채팅·알림 아일랜드를 붙인다 (회원일 때만 불러오는 조각 — 비로그인 방문자는 받지 않는다).
 * 다른 화면은 AppTopBar가 서버에서 바로 그린다 (client:idle).
 */
import { h, render } from 'preact';
import ChatBadge from '../components/islands/ChatBadge';
import NotificationBell from '../components/islands/NotificationBell';

export function mountHeaderIslands(
  root: HTMLElement,
  m: { id: string; admin: boolean },
) {
  // 공개 화면(여행자 화면)이므로 여행자 쪽 채팅(영문). 관리자는 알림 종만(한글)
  const lang = m.admin ? 'ko' : 'en';
  const chat = root.querySelector<HTMLElement>('[data-chat-mount]');
  if (chat) render(h(ChatBadge, { userId: m.id, lang, href: '/chats' }), chat);
  const bell = root.querySelector<HTMLElement>('[data-bell-mount]');
  if (bell) render(h(NotificationBell, { userId: m.id, lang }), bell);
}
