import { useState, useEffect } from 'react';
import type { FormEvent } from 'react';
import { Navigate, useLocation } from 'react-router-dom';
import { useAuth } from '@/contexts/AuthContext';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Alert, AlertDescription } from '@/components/ui/alert';
import { Loader2, User, Lock, Truck, AlertCircle } from 'lucide-react';
import { WorkWechatAuth } from '@/components/WorkWechatAuth';
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { isMobile } from '@/utils/device';
import { FAST_ENTRY_ORIGIN } from '@/lib/entryHandoffRuntime';

export default function Auth() {
  const [usernameOrEmail, setUsernameOrEmail] = useState('');
  const [password, setPassword] = useState('');
  const [error, setError] = useState('');
  const [isLoading, setIsLoading] = useState(false);
  const { user, profile, signIn } = useAuth();
  const location = useLocation();
  // 从企业微信授权相关的地址进来（?source=work_wechat）时默认打开企业微信页签，授权回调才会被处理
  const isWorkWechatSource = new URLSearchParams(location.search).get('source') === 'work_wechat';

  // 检测是否在企业微信环境中
  const isInWorkWechat = () => {
    const ua = navigator.userAgent.toLowerCase();
    return ua.includes('wxwork');
  };

  // 如果已经登录，根据角色重定向到目标页面
  if (user && profile) {
    // 调试日志
    console.log('Auth.tsx - 用户已登录，准备跳转');
    console.log('  角色:', profile.role);
    console.log('  是否移动端:', isMobile());
    
    // 定义角色默认首页映射
    const roleHomePage: Record<string, { pc: string; mobile: string }> = {
      partner: {
        // 合作方门户为独立入口（与主站共享同一 Supabase 登录态），PC/移动同址
        pc: '/partner.html',
        mobile: '/partner.html'
      },
      fleet_manager: {
        pc: '/m/internal/fleet-dashboard',  // 暂时PC端也用移动端页面
        mobile: '/m/internal/fleet-dashboard'
      },
      driver: {
        pc: '/m/internal/driver-dashboard',  // 暂时PC端也用移动端页面
        mobile: '/m/internal/driver-dashboard'
      },
      finance: {
        pc: '/dashboard/financial',
        mobile: '/m/dashboard/financial'
      },
      operator: {
        pc: '/business-entry',
        mobile: '/m/business-entry'
      }
    };
    
    // 获取该角色的默认首页
    const defaultHome = roleHomePage[profile.role];
    
    if (defaultHome) {
      const targetPath = isMobile() ? defaultHome.mobile : defaultHome.pc;
      console.log('  跳转路径:', targetPath);
      console.log('  完整映射:', JSON.stringify(defaultHome));
      
      // 强制验证路径
      if (profile.role === 'driver' && !targetPath.startsWith('/m/internal/')) {
        console.error('❌ 错误！司机跳转路径不正确:', targetPath);
        console.error('应该是: /m/internal/driver-dashboard');
        console.error('实际是:', targetPath);
        // 强制修正
        return <Navigate to="/m/internal/driver-dashboard" replace />;
      }
      
      return <Navigate to={targetPath} replace />;
    }
    
    // 其他角色（admin, business, viewer）使用原来的跳转逻辑
    console.log('  未匹配角色，使用默认跳转');
    const from = location.state?.from?.pathname || '/';
    return <Navigate to={from} replace />;
  }

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError('');
    
    if (!usernameOrEmail.trim() || !password.trim()) {
      setError('请输入用户名/邮箱和密码');
      return;
    }

    setIsLoading(true);
    
    try {
      const result = await signIn(usernameOrEmail, password);
      if (result.error) {
        setError(result.error);
      }
    } catch (err) {
      setError('登录失败，请重试');
    } finally {
      setIsLoading(false);
    }
  };

  const handleWorkWechatSuccess = () => {
    // 企业微信登录成功后，由 onAuthStateChange 处理跳转
    if (profile) {
      // 复用角色首页映射表
      const roleHomePage: Record<string, { pc: string; mobile: string }> = {
        partner: { pc: '/partner.html', mobile: '/partner.html' },
        fleet_manager: { pc: '/m/internal/fleet-dashboard', mobile: '/m/internal/fleet-dashboard' },
        driver: { pc: '/m/internal/driver-dashboard', mobile: '/m/internal/driver-dashboard' },
        finance: { pc: '/dashboard/financial', mobile: '/m/dashboard/financial' },
        operator: { pc: '/business-entry', mobile: '/m/business-entry' }
      };
      
      const defaultHome = roleHomePage[profile.role];
      if (defaultHome) {
        const targetPath = isMobile() ? defaultHome.mobile : defaultHome.pc;
        window.location.href = targetPath;
        return;
      }
    }
    
    // 其他角色按原逻辑跳转
    const from = location.state?.from?.pathname || '/';
    window.location.href = from;
  };

  return (
    <div className="min-h-screen flex items-center justify-center p-4 bg-gradient-to-br from-blue-50 to-indigo-100">
      <div className="w-full max-w-md space-y-6">
        <div className="text-center">
          <div className="flex justify-center mb-4">
            <div className="p-3 bg-primary rounded-full">
              <Truck className="h-8 w-8 text-primary-foreground" />
            </div>
          </div>
          <h1 className="text-3xl font-bold text-gray-900">物流业务跟踪系统</h1>
          <p className="text-gray-600 mt-2">请选择登录方式</p>
        </div>

        <Tabs defaultValue={isInWorkWechat() || isWorkWechatSource ? "wechat" : "password"} className="w-full">
          <TabsList className="grid w-full grid-cols-2">
            <TabsTrigger value="wechat">企业微信</TabsTrigger>
            <TabsTrigger value="password">用户名/密码</TabsTrigger>
          </TabsList>
          
          <TabsContent value="wechat" className="mt-6">
            <WorkWechatAuth onSuccess={handleWorkWechatSuccess} />
          </TabsContent>
          
          <TabsContent value="password" className="mt-6">
            <Card>
              <CardHeader>
                <CardTitle className="text-2xl font-bold text-center">系统登录</CardTitle>
                <CardDescription className="text-center">
                  请输入您的用户名或邮箱和密码
                </CardDescription>
              </CardHeader>
              <CardContent>
                <form onSubmit={handleSubmit} className="space-y-4">
                  {error && (
                    <Alert variant="destructive">
                      <AlertCircle className="h-4 w-4" />
                      <AlertDescription>{error}</AlertDescription>
                    </Alert>
                  )}
                  
                  <div className="space-y-2">
                    <Label htmlFor="usernameOrEmail">用户名/邮箱</Label>
                    <div className="relative">
                      <User className="absolute left-3 top-3 h-4 w-4 text-muted-foreground" />
                      <Input
                        id="usernameOrEmail"
                        type="text"
                        placeholder="请输入用户名或邮箱"
                        value={usernameOrEmail}
                        onChange={(e) => setUsernameOrEmail(e.target.value)}
                        className="pl-10"
                        disabled={isLoading}
                      />
                    </div>
                  </div>
                  
                  <div className="space-y-2">
                    <Label htmlFor="password">密码</Label>
                    <div className="relative">
                      <Lock className="absolute left-3 top-3 h-4 w-4 text-muted-foreground" />
                      <Input
                        id="password"
                        type="password"
                        placeholder="请输入密码"
                        value={password}
                        onChange={(e) => setPassword(e.target.value)}
                        className="pl-10"
                        disabled={isLoading}
                      />
                    </div>
                  </div>
                  
                  <Button type="submit" className="w-full" disabled={isLoading}>
                    {isLoading ? (
                      <>
                        <Loader2 className="mr-2 h-4 w-4 animate-spin" />
                        登录中...
                      </>
                    ) : (
                      '登录'
                    )}
                  </Button>
                </form>
                
              </CardContent>
            </Card>
          </TabsContent>
        </Tabs>

        {FAST_ENTRY_ORIGIN && (
          <p className="text-center text-xs text-muted-foreground">
            登录后将自动切换到更快的访问入口；如需留在当前入口，请在地址后加 ?stay=1
          </p>
        )}
      </div>
    </div>
  );
}
