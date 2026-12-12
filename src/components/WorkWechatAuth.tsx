import { useEffect, useRef } from 'react';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { relaxedSupabase as supabase } from '@/lib/supabase-helpers';
import { useAuth } from '@/contexts/AuthContext';
import { LEGACY_ENTRY_ORIGIN, claimWorkWechatAutoStart, clearWorkWechatAutoStart } from '@/lib/entryHandoffRuntime';
import { toast } from 'sonner';

declare global {
  interface Window {
    wx: {
      agentConfig: (config: {
        corpid: string;
        agentid: string;
        timestamp: number;
        nonceStr: string;
        signature: string;
        jsApiList: string[];
      }) => void;
      ready: (callback: () => void) => void;
      error: (callback: (res: { errMsg: string }) => void) => void;
    };
  }
}

interface WorkWechatAuthProps {
  onSuccess?: () => void;
}

export function WorkWechatAuth({ onSuccess }: WorkWechatAuthProps) {
  const { user } = useAuth();
  const corpId = "ww074db5e6770417d9";
  const agentId = "1000002";
  
  // 创建一个 ref 来防止重复执行认证逻辑
  const isProcessingAuth = useRef(false);

  // 检测是否在企业微信环境中
  const isInWorkWechat = () => {
    const ua = navigator.userAgent.toLowerCase();
    return ua.includes('wxwork');
  };

  useEffect(() => {
    // 如果用户已登录，则跳转
    if (user && onSuccess) {
      onSuccess();
    }
  }, [user, onSuccess]);

  // 企业微信认证
  const handleWorkWechatAuth = async () => {
    try {
      // 获取企业微信授权码
      const code = new URLSearchParams(window.location.search).get('code');
      
      if (!code) {
        // 备用入口构建：企业微信回调域名只登记在主入口，去主入口完成授权。
        // return_to 告诉主入口登录后把凭证交回本入口（主入口只接受白名单内的地址）
        if (LEGACY_ENTRY_ORIGIN) {
          const returnUrl = `${LEGACY_ENTRY_ORIGIN}/auth?source=work_wechat&return_to=${encodeURIComponent(window.location.origin)}`;
          window.location.href = returnUrl;
          return;
        }

        // 重定向到企业微信授权页面
        const redirectUri = encodeURIComponent(window.location.origin + '/auth?source=work_wechat');
        const authUrl = `https://open.weixin.qq.com/connect/oauth2/authorize?appid=${corpId}&redirect_uri=${redirectUri}&response_type=code&scope=snsapi_base&agentid=${agentId}&state=AUTH#wechat_redirect`;
        window.location.href = authUrl;
        return;
      }

      // 检查是否是企业微信回调
      const source = new URLSearchParams(window.location.search).get('source');
      if (source === 'work_wechat' && code) {
        toast.info('正在验证企业微信身份...');

        // 调用后端认证接口
        const { data, error } = await supabase.functions.invoke('work-wechat-auth', {
          body: {
            code,
            corpId,
            agentId
          }
        });

        if (error) {
          console.error('企业微信认证失败:', error);
          toast.error(`企业微信认证失败: ${error.message || '网络错误'}`);
          // 清除URL参数，避免重复尝试
          window.history.replaceState({}, '', '/auth');
          return;
        }

        if (data?.success) {
          toast.success('企业微信认证成功，正在登录...');
          
          // 检查是否有 auth_url 或 action_link (Magic Link)
          const authUrl = data.auth_url || data.action_link;
          if (authUrl) {
            window.location.href = authUrl;
          } else if (data.session && data.session.access_token) {
            // 如果有会话数据，直接设置会话
            const { error: sessionError } = await supabase.auth.setSession({
              access_token: data.session.access_token,
              refresh_token: data.session.refresh_token,
            });
            
            if (sessionError) {
              console.error('设置会话失败:', sessionError);
              toast.error('登录失败，请重试');
            } else {
              toast.success('登录成功！');
              // 清除URL参数并跳转
              window.history.replaceState({}, '', '/');
              if (onSuccess) onSuccess();
            }
          } else if (data.access_token) {
            // 兼容直接返回 access_token 的情况
            const { error: sessionError } = await supabase.auth.setSession({
              access_token: data.access_token,
              refresh_token: data.refresh_token,
            });
            
            if (sessionError) {
              console.error('设置会话失败:', sessionError);
              toast.error('登录失败，请重试');
            } else {
              toast.success('登录成功！');
              // 清除URL参数并跳转
              window.history.replaceState({}, '', '/');
              if (onSuccess) onSuccess();
            }
          } else {
            console.error('认证成功但缺少登录信息，完整返回数据:', JSON.stringify(data, null, 2));
            toast.error('认证成功但登录信息不完整，请联系管理员检查配置');
          }
        } else {
          console.error('认证响应异常:', data);
          toast.error(`企业微信认证失败: ${data?.error || '未知错误'}`);
          // 清除URL参数
          window.history.replaceState({}, '', '/auth');
        }
      }

    } catch (error) {
      console.error('企业微信认证错误:', error);
      toast.error(`企业微信认证失败: ${error.message || '网络连接错误'}`);
      // 清除URL参数
      window.history.replaceState({}, '', '/auth');
    }
  };

  // 在企业微信环境中自动触发认证或检测URL中的code
  useEffect(() => {
    // 如果正在处理中，则直接返回，防止重复执行
    if (isProcessingAuth.current) {
      return;
    }

    const code = new URLSearchParams(window.location.search).get('code');
    const source = new URLSearchParams(window.location.search).get('source');
    
    if (code && source === 'work_wechat' && !user) {
      // 在调用前设置标志位，表示处理已开始
      isProcessingAuth.current = true;
      // 企业微信已经带着授权码回来，解除"刚自动发起过"的标记
      clearWorkWechatAutoStart();
      handleWorkWechatAuth();
      return;
    }

    // 从 /auth?source=work_wechat 进来且没有授权码：自动发起企业微信授权。
    // 60 秒内刚发起过、或企业微信返回错误/被拒绝时不再自动发起（否则会和企业微信之间来回跳），
    // 停在登录页由用户手动点击。
    if (source === 'work_wechat' && !code) {
      const decision = claimWorkWechatAutoStart();
      if (decision === 'start') {
        isProcessingAuth.current = true;
        handleWorkWechatAuth();
      } else if (decision === 'recent') {
        toast.info('未完成企业微信授权，如需继续请点击下方按钮');
      } else if (decision === 'error') {
        toast.error('企业微信授权未完成，请点击下方按钮重试');
      }
    }
  }, []);

  return (
    <Card className="w-full max-w-md mx-auto">
      <CardHeader className="text-center">
        <CardTitle className="text-2xl font-bold">企业微信登录</CardTitle>
        <CardDescription>
          使用企业微信账号登录系统
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        <Button 
          onClick={handleWorkWechatAuth}
          className="w-full bg-green-600 hover:bg-green-700"
          size="lg"
        >
          企业微信授权登录
        </Button>
        
        <div className="text-center">
          <p className="text-xs text-muted-foreground">
            点击按钮将跳转到企业微信进行身份验证
          </p>
        </div>
        
        <div className="text-center">
          <p className="text-sm text-muted-foreground">
            企业ID: {corpId}
          </p>
          <p className="text-sm text-muted-foreground">
            应用ID: {agentId}
          </p>
        </div>
      </CardContent>
    </Card>
  );
}
